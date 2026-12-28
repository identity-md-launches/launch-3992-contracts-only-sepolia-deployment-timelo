// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropH20} from "src/TimeLockMerkleDropH20.sol";
import {TimeLockMerkleDropH20Harness} from "./harness/TimeLockMerkleDropH20Harness.sol";
import {KnownDropTree} from "./utils/KnownDropTree.sol";
import {RecordingSweepReceiver, RefundingSweepOwner, ForcedEther} from "./utils/SweepActors.sol";

/// @notice Additional failure paths and properties of the vault.
/// @dev Constructor tests deploy the production contract. The rest use the harness, which changes only
///      the root: the vault refuses empty proofs and the production leaves were not supplied.
/// forge-config: default.fuzz.runs = 1000
contract TimeLockMerkleDropH20AdversarialTest is Test {
    uint64 internal constant UNLOCK = 1_798_722_000;
    uint64 internal constant EXPIRY = 1_798_808_400;
    bytes32 internal constant ROOT = 0xd6eaf8d2ae46faa767fe2d207e521857f598af24b0fc3979da7c368142b8d74a;

    TimeLockMerkleDropH20 internal drop;
    bytes32 internal validLeaf;
    bytes32[] internal validProof;
    address internal alice;
    address internal bob;
    address internal owner;

    function setUp() public {
        drop = new TimeLockMerkleDropH20Harness(KnownDropTree.root());
        validLeaf = KnownDropTree.leaf(0);
        validProof = KnownDropTree.proof(0);
        alice = makeAddr("additional-claimant");
        bob = makeAddr("additional-observer");
        owner = drop.owner();
    }

    function testFuzz_constructorAcceptsFullWidthTimestamps(uint256 timestamp) public {
        vm.warp(timestamp);
        TimeLockMerkleDropH20 fresh = new TimeLockMerkleDropH20();
        assertGt(address(fresh).code.length, 0);
        assertEq(fresh.MERKLE_ROOT(), ROOT);
        assertEq(fresh.owner(), owner);
        assertEq(fresh.claimCount(), 0);
    }

    function test_constructorAtZeroAndMaxTimestamp() public {
        vm.warp(0);
        TimeLockMerkleDropH20 atZero = new TimeLockMerkleDropH20();
        assertFalse(atZero.isWindowOpen());
        vm.warp(type(uint256).max);
        TimeLockMerkleDropH20 atMax = new TimeLockMerkleDropH20();
        assertFalse(atMax.isWindowOpen());
        assertEq(atZero.owner(), atMax.owner());
    }

    function test_claimEventHasExactlyTheSpecifiedTopicsAndData() public {
        vm.warp(EXPIRY - 1);
        vm.recordLogs();
        vm.prank(alice, bob);
        drop.claim(type(uint256).max, validLeaf, validProof);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].emitter, address(drop));
        assertEq(logs[0].topics.length, 4);
        assertEq(logs[0].topics[0], keccak256("DropClaimed(uint8,uint256,address,bytes32,uint64)"));
        assertEq(logs[0].topics[1], bytes32(uint256(20)));
        assertEq(logs[0].topics[2], bytes32(type(uint256).max));
        assertEq(logs[0].topics[3], bytes32(uint256(uint160(alice))));
        assertEq(logs[0].data, abi.encode(validLeaf, uint64(EXPIRY - 1)));
        _assertRecord(type(uint256).max, alice, validLeaf, EXPIRY - 1);
    }

    function test_all256BitsOfOneWordRemainSet() public {
        vm.warp(UNLOCK);
        bytes32[] memory proof = validProof;
        for (uint256 i; i < 256; ++i) {
            vm.prank(alice);
            drop.claim(i, validLeaf, proof);
        }
        for (uint256 i; i < 256; ++i) {
            assertTrue(drop.isClaimed(i), "setting a later bit must preserve earlier bits");
            _assertRecord(i, alice, validLeaf, UNLOCK);
        }
        assertEq(drop.claimCount(), 256);
        assertFalse(drop.isClaimed(256));
        assertFalse(drop.isClaimed(type(uint256).max));
    }

    function testFuzz_bitmapNeighborsAndAdjacentWordDoNotAlias(uint256 index, uint256 offsetSeed) public {
        uint64 timestamp = uint64(bound(offsetSeed, UNLOCK, EXPIRY - 1));
        uint256 neighbor = index ^ 1;
        uint256 otherWord = index ^ 256;
        vm.warp(timestamp);
        vm.prank(alice);
        drop.claim(index, validLeaf, validProof);
        _assertRecord(neighbor, address(0), bytes32(0), 0);
        _assertRecord(otherWord, address(0), bytes32(0), 0);
        assertFalse(drop.isClaimed(neighbor));
        assertFalse(drop.isClaimed(otherWord));

        vm.prank(bob);
        drop.claim(neighbor, validLeaf, validProof);
        vm.prank(owner);
        drop.claim(otherWord, validLeaf, validProof);
        _assertRecord(index, alice, validLeaf, timestamp);
        _assertRecord(neighbor, bob, validLeaf, timestamp);
        _assertRecord(otherWord, owner, validLeaf, timestamp);
        assertTrue(drop.isClaimed(index));
        assertTrue(drop.isClaimed(neighbor));
        assertTrue(drop.isClaimed(otherWord));
        assertEq(drop.claimCount(), 3);
    }

    function testFuzz_badProofCannotChangeRecordCountOrETH(uint256 index, bytes32 badLeaf, uint96 funding) public {
        if (badLeaf == validLeaf) badLeaf = bytes32(uint256(validLeaf) ^ 1);
        _fund(funding);
        vm.warp(UNLOCK);
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        drop.claim(index, badLeaf, validProof);
        assertEq(address(drop).balance, funding);
        assertFalse(drop.isClaimed(index));
        _assertRecord(index, address(0), bytes32(0), 0);
        assertEq(drop.claimCount(), 0);

        // A rejected attempt must not consume the index.
        vm.prank(bob);
        drop.claim(index, validLeaf, validProof);
        _assertRecord(index, bob, validLeaf, UNLOCK);
        assertEq(drop.claimCount(), 1);
        assertEq(address(drop).balance, funding);
    }

    function testFuzz_duplicateCannotOverwriteOriginalRecord(uint256 index, uint256 laterSeed) public {
        vm.warp(UNLOCK);
        vm.prank(alice);
        drop.claim(index, validLeaf, validProof);
        vm.warp(bound(laterSeed, UNLOCK, EXPIRY - 1));
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(TimeLockMerkleDropH20.AlreadyClaimed.selector, index));
        drop.claim(index, bytes32(0), validProof);
        _assertRecord(index, alice, validLeaf, UNLOCK);
        assertEq(drop.claimCount(), 1);
    }

    function test_expiryTakesPrecedenceOverDuplicateAndBadProof() public {
        vm.warp(UNLOCK);
        vm.prank(alice);
        drop.claim(255, validLeaf, validProof);
        vm.warp(EXPIRY);
        vm.expectRevert(abi.encodeWithSelector(TimeLockMerkleDropH20.DropExpired.selector, EXPIRY, EXPIRY));
        drop.claim(255, bytes32(0), validProof);
        _assertRecord(255, alice, validLeaf, UNLOCK);
        assertEq(drop.claimCount(), 1);
    }

    function test_proofViewIsIndependentOfTimeAndClaimStatus() public {
        bytes32[] memory proof = validProof;
        vm.warp(0);
        assertTrue(drop.verifyLeaf(validLeaf, proof));
        vm.warp(UNLOCK);
        vm.prank(alice);
        drop.claim(0, validLeaf, proof);
        assertTrue(drop.verifyLeaf(validLeaf, proof));
        vm.warp(EXPIRY);
        assertTrue(drop.verifyLeaf(validLeaf, proof));
        assertFalse(drop.verifyLeaf(bytes32(0), proof));
        _assertRecord(0, alice, validLeaf, UNLOCK);
        assertEq(drop.claimCount(), 1);
    }

    function test_claimRejectsETHAndNeverMintsOrPaysAClaimant() public {
        _fund(3 ether);
        vm.deal(alice, 1 ether);
        vm.warp(UNLOCK);
        vm.prank(alice);
        (bool ok,) = address(drop).call{value: 1}(abi.encodeCall(drop.claim, (1, validLeaf, validProof)));
        assertFalse(ok, "claims are nonpayable");
        assertFalse(drop.isClaimed(1));
        assertEq(alice.balance, 1 ether);
        vm.prank(alice);
        drop.claim(1, validLeaf, validProof);
        assertEq(alice.balance, 1 ether, "claim has zero native payout or fee");
        assertEq(address(drop).balance, 3 ether);
        assertEq(drop.totalSupply(), 0);
    }

    function testFuzz_sweepBeforeExpiryPreservesAllBalances(uint256 timestamp, uint96 funding) public {
        uint64 ts = uint64(bound(timestamp, 0, EXPIRY - 1));
        uint256 amount = bound(uint256(funding), 1, type(uint96).max);
        _fund(amount);
        vm.warp(ts);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(TimeLockMerkleDropH20.NotYetExpired.selector, EXPIRY, ts));
        drop.sweepAfterExpiry(payable(alice));
        assertEq(address(drop).balance, amount);
        assertEq(alice.balance, 0);
    }

    function testFuzz_sweepPaysEveryWeiWithNoFee(uint96 funding, uint256 laterSeed) public {
        uint256 amount = bound(uint256(funding), 1, type(uint96).max);
        RecordingSweepReceiver receiver = new RecordingSweepReceiver();
        _fund(amount);
        vm.warp(bound(laterSeed, EXPIRY, type(uint256).max));
        vm.prank(owner);
        drop.sweepAfterExpiry(payable(address(receiver)));
        assertEq(address(drop).balance, 0);
        assertEq(address(receiver).balance, amount);
        assertEq(receiver.received(), amount);
        assertEq(receiver.calls(), 1);
        assertEq(drop.totalSupply(), 0);
    }

    function test_forcedETHAndOneWeiCanBeSweptAtExpiry() public {
        vm.deal(address(this), 1);
        new ForcedEther{value: 1}(payable(address(drop)));
        assertEq(address(drop).balance, 1);
        vm.warp(EXPIRY);
        vm.prank(owner);
        drop.sweepAfterExpiry(payable(alice));
        assertEq(alice.balance, 1);
        assertEq(address(drop).balance, 0);
    }

    function test_zeroDepositDoesNotCreateAnythingToSweep() public {
        (bool ok,) = address(drop).call("");
        assertTrue(ok);
        vm.warp(EXPIRY);
        vm.prank(owner);
        vm.expectRevert(TimeLockMerkleDropH20.NothingToSweep.selector);
        drop.sweepAfterExpiry(payable(alice));
        assertEq(drop.claimCount(), 0);
        assertEq(drop.totalSupply(), 0);
    }

    function test_rejectedSweepCanRetrySameReceiverAndGuardResets() public {
        RecordingSweepReceiver receiver = new RecordingSweepReceiver();
        receiver.setRejecting(true);
        _fund(7 ether);
        vm.warp(EXPIRY);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(TimeLockMerkleDropH20.SweepFailed.selector, address(receiver), 7 ether));
        drop.sweepAfterExpiry(payable(address(receiver)));
        assertEq(address(drop).balance, 7 ether);
        assertEq(address(receiver).balance, 0);
        assertEq(receiver.calls(), 0);

        receiver.setRejecting(false);
        vm.prank(owner);
        drop.sweepAfterExpiry(payable(address(receiver)));
        assertEq(address(drop).balance, 0);
        assertEq(receiver.received(), 7 ether);
        assertEq(receiver.calls(), 1);
    }

    function test_ownerInTxOriginDoesNotAuthorizeSweep() public {
        _fund(1 ether);
        vm.warp(EXPIRY);
        vm.prank(alice, owner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        drop.sweepAfterExpiry(payable(alice));
        assertEq(address(drop).balance, 1 ether);
        assertEq(alice.balance, 0);
    }

    function test_pendingOwnerHasNoSweepPowerAndCanBeReplaced() public {
        _fund(1 ether);
        vm.warp(EXPIRY);
        vm.prank(owner);
        drop.transferOwnership(alice);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        drop.sweepAfterExpiry(payable(alice));
        vm.prank(owner);
        drop.transferOwnership(bob);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        drop.acceptOwnership();
        vm.prank(bob);
        drop.acceptOwnership();
        assertEq(drop.owner(), bob);
        assertEq(drop.pendingOwner(), address(0));
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, owner));
        drop.sweepAfterExpiry(payable(alice));
        vm.prank(bob);
        drop.sweepAfterExpiry(payable(alice));
        assertEq(alice.balance, 1 ether);
    }

    function test_sweepDoesNotEraseClaimsOrReopenWindow() public {
        _fund(1 ether);
        vm.warp(UNLOCK);
        vm.prank(alice);
        drop.claim(256, validLeaf, validProof);
        vm.warp(EXPIRY);
        vm.prank(owner);
        drop.sweepAfterExpiry(payable(bob));
        assertTrue(drop.isClaimed(256));
        _assertRecord(256, alice, validLeaf, UNLOCK);
        assertEq(drop.claimCount(), 1);
        assertFalse(drop.isWindowOpen());
        vm.expectRevert(abi.encodeWithSelector(TimeLockMerkleDropH20.DropExpired.selector, EXPIRY, EXPIRY));
        drop.claim(257, validLeaf, validProof);
        assertFalse(drop.isClaimed(257));
    }

    function test_reentryIsBlockedWithAuthorizedCallerAndRefundedBalance() public {
        RecordingSweepReceiver receiver = new RecordingSweepReceiver();
        RefundingSweepOwner receiverOwner = _installContractOwner(payable(address(receiver)));
        _fund(2 ether);
        vm.warp(EXPIRY);
        receiverOwner.sweep(payable(address(receiverOwner)));
        assertEq(receiverOwner.balanceSeen(), 0, "value left before the callback");
        assertEq(receiverOwner.callbacks(), 1);
        assertFalse(receiverOwner.innerSucceeded());
        assertEq(
            receiverOwner.innerError(), abi.encodeWithSelector(ReentrancyGuard.ReentrancyGuardReentrantCall.selector)
        );
        assertEq(address(receiverOwner).balance, 2 ether - 1);
        assertEq(address(drop).balance, 1, "refunded wei cannot be swept by a nested call");
        assertEq(address(receiver).balance, 0);
        receiverOwner.sweep(payable(address(receiver)));
        assertEq(receiver.received(), 1, "guard resets for the next transaction");
        assertEq(address(drop).balance, 0);
    }

    function test_bubbledReentryRollsBackRefundAndCanRetry() public {
        RecordingSweepReceiver receiver = new RecordingSweepReceiver();
        RefundingSweepOwner receiverOwner = _installContractOwner(payable(address(receiver)));
        receiverOwner.setBubble(true);
        _fund(2 ether);
        vm.warp(EXPIRY);
        vm.expectRevert(
            abi.encodeWithSelector(TimeLockMerkleDropH20.SweepFailed.selector, address(receiverOwner), 2 ether)
        );
        receiverOwner.sweep(payable(address(receiverOwner)));
        assertEq(address(drop).balance, 2 ether);
        assertEq(address(receiverOwner).balance, 0);
        assertEq(receiverOwner.callbacks(), 0);
        assertEq(receiver.received(), 0);
        receiverOwner.sweep(payable(address(receiver)));
        assertEq(receiver.received(), 2 ether);
        assertEq(address(drop).balance, 0);
    }

    function _installContractOwner(address payable sink) internal returns (RefundingSweepOwner receiverOwner) {
        receiverOwner = new RefundingSweepOwner(drop, sink);
        vm.prank(owner);
        drop.transferOwnership(address(receiverOwner));
        receiverOwner.acceptOwnership();
        assertEq(drop.owner(), address(receiverOwner));
    }

    function _fund(uint256 amount) internal {
        vm.deal(address(this), amount);
        (bool ok,) = address(drop).call{value: amount}("");
        assertTrue(ok);
    }

    function _assertRecord(uint256 index, address expectedClaimant, bytes32 expectedLeaf, uint64 expectedTime)
        internal
        view
    {
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(index);
        assertEq(claimant, expectedClaimant);
        assertEq(leaf, expectedLeaf);
        assertEq(claimedAt, expectedTime);
    }
}
