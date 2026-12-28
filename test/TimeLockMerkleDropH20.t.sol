// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {TimeLockMerkleDropH20} from "../src/TimeLockMerkleDropH20.sol";
import {DeployTimeLockMerkleDropH20} from "../script/DeployTimeLockMerkleDropH20.s.sol";

/// @dev Recipient that refuses ETH.
contract RejectingReceiver {
    receive() external payable {
        revert("no thanks");
    }
}

/// @dev Code etched at the owner address so that the owner is a contract which re-enters
///      `sweepAfterExpiry` while receiving the swept ETH.
contract ReenteringOwner {
    TimeLockMerkleDropH20 public drop;
    bool public bubble;
    uint256 public reentered;
    bytes public lastError;

    function setDrop(TimeLockMerkleDropH20 drop_, bool bubble_) external {
        drop = drop_;
        bubble = bubble_;
    }

    function sweep(address payable to) external {
        drop.sweepAfterExpiry(to);
    }

    receive() external payable {
        ++reentered;
        try drop.sweepAfterExpiry(payable(address(this))) {}
        catch (bytes memory err) {
            lastError = err;
            if (bubble) {
                // Surface the inner failure so the outer sweep reverts with SweepFailed.
                assembly ("memory-safe") {
                    revert(add(err, 32), mload(err))
                }
            }
        }
    }
}

/// @notice Tests against the production contract exactly as it will be deployed: constants, views,
///         zero-argument construction, time window, sweep gating, reentrancy and ownership.
contract TimeLockMerkleDropH20Test is Test {
    uint64 internal constant UNLOCK_AT = 1_798_722_000;
    uint64 internal constant EXPIRES_AT = 1_798_808_400;
    bytes32 internal constant ROOT = 0xd6eaf8d2ae46faa767fe2d207e521857f598af24b0fc3979da7c368142b8d74a;
    address internal constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    TimeLockMerkleDropH20 internal drop;
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    function setUp() public {
        // Deploy through the reference script so the zero-argument deploy path is what is tested.
        drop = new DeployTimeLockMerkleDropH20().deploy();
    }

    // ------------------------------------------------------------------ constants and metadata

    function test_constantsMatchBrief() public view {
        assertEq(drop.DROP_HOUR(), 20, "DROP_HOUR");
        assertEq(drop.UNLOCK_AT(), UNLOCK_AT, "UNLOCK_AT");
        assertEq(drop.EXPIRES_AT(), EXPIRES_AT, "EXPIRES_AT");
        assertEq(drop.EXPIRES_AT() - drop.UNLOCK_AT(), 86_400, "window is exactly 24h");
        assertEq(drop.MERKLE_ROOT(), ROOT, "MERKLE_ROOT");
        assertEq(drop.OWNER(), OWNER, "OWNER constant");
        assertEq(drop.owner(), OWNER, "owner()");
        assertEq(drop.symbol(), "TLMD20", "symbol");
        assertEq(drop.totalSupply(), 0, "totalSupply");
        assertEq(drop.claimCount(), 0, "claimCount");
    }

    function test_ownerIsNeitherDeployerNorZero() public view {
        assertTrue(drop.owner() != address(this), "owner must not be the deployer / factory");
        assertTrue(drop.owner() != address(0), "owner must be set");
        assertEq(drop.pendingOwner(), address(0), "no pending owner");
    }

    function test_runtimeFitsEip170() public view {
        assertGt(address(drop).code.length, 0);
        assertLe(address(drop).code.length, 24_576);
    }

    // ------------------------------------------------------------------ construction

    function test_constructorDeploysBeforeUnlock() public {
        vm.warp(1);
        new TimeLockMerkleDropH20();
        vm.warp(UNLOCK_AT - 1);
        new TimeLockMerkleDropH20();
    }

    function test_constructorDeploysDuringWindow() public {
        vm.warp(UNLOCK_AT);
        new TimeLockMerkleDropH20();
        vm.warp(EXPIRES_AT - 1);
        new TimeLockMerkleDropH20();
    }

    function test_constructorDeploysAfterExpiry() public {
        vm.warp(EXPIRES_AT);
        new TimeLockMerkleDropH20();
        vm.warp(type(uint64).max);
        new TimeLockMerkleDropH20();
    }

    function testFuzz_constructorNeverRevertsOnTimestamp(uint64 ts) public {
        vm.warp(ts);
        TimeLockMerkleDropH20 fresh = new TimeLockMerkleDropH20();
        assertEq(fresh.owner(), OWNER);
        assertEq(fresh.MERKLE_ROOT(), ROOT);
    }

    // ------------------------------------------------------------------ window view

    function test_isWindowOpenBoundaries() public {
        vm.warp(UNLOCK_AT - 1);
        assertFalse(drop.isWindowOpen(), "closed one second before unlock");
        vm.warp(UNLOCK_AT);
        assertTrue(drop.isWindowOpen(), "open at unlock");
        vm.warp(UNLOCK_AT + 12 hours);
        assertTrue(drop.isWindowOpen(), "open mid-window");
        vm.warp(EXPIRES_AT - 1);
        assertTrue(drop.isWindowOpen(), "open one second before expiry");
        vm.warp(EXPIRES_AT);
        assertFalse(drop.isWindowOpen(), "closed at expiry");
    }

    function testFuzz_isWindowOpenMatchesDefinition(uint64 ts) public {
        vm.warp(ts);
        assertEq(drop.isWindowOpen(), ts >= UNLOCK_AT && ts < EXPIRES_AT);
    }

    // ------------------------------------------------------------------ claim time gating (production root)

    function test_claimRevertsOneSecondBeforeUnlock() public {
        vm.warp(UNLOCK_AT - 1);
        bytes32[] memory proof;
        vm.expectRevert(abi.encodeWithSelector(TimeLockMerkleDropH20.NotYetUnlocked.selector, UNLOCK_AT, UNLOCK_AT - 1));
        drop.claim(0, ROOT, proof);
    }

    function test_claimRevertsAtExpiry() public {
        vm.warp(EXPIRES_AT);
        bytes32[] memory proof;
        vm.expectRevert(abi.encodeWithSelector(TimeLockMerkleDropH20.DropExpired.selector, EXPIRES_AT, EXPIRES_AT));
        drop.claim(0, ROOT, proof);
    }

    function test_timeChecksPrecedeProofCheck() public {
        bytes32[] memory proof;
        vm.warp(UNLOCK_AT - 1);
        vm.expectRevert(abi.encodeWithSelector(TimeLockMerkleDropH20.NotYetUnlocked.selector, UNLOCK_AT, UNLOCK_AT - 1));
        drop.claim(0, bytes32(0), proof);
        vm.warp(EXPIRES_AT);
        vm.expectRevert(abi.encodeWithSelector(TimeLockMerkleDropH20.DropExpired.selector, EXPIRES_AT, EXPIRES_AT));
        drop.claim(0, bytes32(0), proof);
    }

    function test_claimRevertsOnInvalidProofInsideWindow() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = new bytes32[](1);
        proof[0] = keccak256("sibling");
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        drop.claim(0, keccak256("not a leaf"), proof);
        assertFalse(drop.isClaimed(0));
        assertEq(drop.claimCount(), 0);
    }

    /// @dev The public root with an empty proof satisfies `MerkleProof.verify` (and so `verifyLeaf`,
    ///      which the brief defines as exactly that call), but it proves membership of nothing and
    ///      must never be claimable. Success paths are exercised on the known tree in
    ///      TimeLockMerkleDropH20Claims.t.sol.
    function test_claimRejectsRootAsLeafWithEmptyProofAtUnlock() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof;
        assertTrue(drop.verifyLeaf(ROOT, proof), "verifyLeaf stays the plain MerkleProof.verify");

        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        drop.claim(7, ROOT, proof);

        assertFalse(drop.isClaimed(7));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(7);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
        assertEq(drop.claimCount(), 0);
    }

    function test_claimRejectsRootAsLeafOneSecondBeforeExpiry() public {
        vm.warp(EXPIRES_AT - 1);
        bytes32[] memory proof;
        uint256[4] memory idx = [uint256(0), 3, 256, type(uint256).max];
        for (uint256 i; i < idx.length; ++i) {
            vm.prank(bob);
            vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
            drop.claim(idx[i], ROOT, proof);
            assertFalse(drop.isClaimed(idx[i]));
        }
        assertEq(drop.claimCount(), 0);
    }

    function testFuzz_claimRejectsEveryEmptyProof(uint256 index, bytes32 leaf, uint32 offset, address caller) public {
        vm.warp(uint256(UNLOCK_AT) + (uint256(offset) % 86_400));
        bytes32[] memory proof;
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        drop.claim(index, leaf, proof);
        assertFalse(drop.isClaimed(index));
        assertEq(drop.claimCount(), 0);
    }

    function testFuzz_claimRejectsRandomProofOnProductionRoot(uint256 index, bytes32 leaf, bytes32[] calldata proof)
        public
    {
        vm.warp(UNLOCK_AT);
        // Empty proofs are refused outright; a random sibling list cannot hash to the fixed root.
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        drop.claim(index, leaf, proof);
        assertEq(drop.claimCount(), 0);
    }

    // ------------------------------------------------------------------ timestamps beyond uint64

    /// @dev Not reachable on a real chain (block headers carry 64-bit timestamps); pinned so the
    ///      write paths agree with isWindowOpen() and the brief for every uint256 timestamp.
    function test_claimStaysExpiredWhenTimestampWrapsUint64() public {
        bytes32[] memory proof = new bytes32[](1);
        uint256[3] memory wrapped =
            [uint256(type(uint64).max) + 1 + UNLOCK_AT, uint256(type(uint64).max) + 1, type(uint256).max];
        for (uint256 i; i < wrapped.length; ++i) {
            vm.warp(wrapped[i]);
            assertFalse(drop.isWindowOpen());
            vm.expectRevert(
                abi.encodeWithSelector(TimeLockMerkleDropH20.DropExpired.selector, EXPIRES_AT, type(uint64).max)
            );
            drop.claim(5, ROOT, proof);
        }
    }

    function test_sweepStaysOpenWhenTimestampWrapsUint64() public {
        _fund(1 ether);
        vm.warp(uint256(type(uint64).max) + 1); // truncates to 0
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(alice));
        assertEq(alice.balance, 1 ether);
    }

    function testFuzz_timeGatesAgreeWithWindowViewForAnyTimestamp(uint256 ts) public {
        _fund(1 ether);
        vm.warp(ts);
        bool open = ts >= UNLOCK_AT && ts < EXPIRES_AT;
        assertEq(drop.isWindowOpen(), open);

        // claim: outside the window the time error wins; inside it the (bogus) proof is reached.
        bytes32[] memory proof = new bytes32[](1);
        (bool ok, bytes memory err) =
            address(drop).call(abi.encodeCall(TimeLockMerkleDropH20.claim, (0, bytes32(0), proof)));
        assertFalse(ok);
        bytes4 expected = ts < UNLOCK_AT
            ? TimeLockMerkleDropH20.NotYetUnlocked.selector
            : ts >= EXPIRES_AT
                ? TimeLockMerkleDropH20.DropExpired.selector
                : TimeLockMerkleDropH20.InvalidProof.selector;
        assertEq(bytes4(err), expected);

        // sweep: strictly from EXPIRES_AT on.
        vm.prank(OWNER);
        (ok,) = address(drop).call(abi.encodeCall(TimeLockMerkleDropH20.sweepAfterExpiry, (payable(alice))));
        assertEq(ok, ts >= EXPIRES_AT);
        assertEq(alice.balance, ts >= EXPIRES_AT ? 1 ether : 0);
    }

    function test_unclaimedRecordIsEmpty() public view {
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(123_456);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(claimedAt, 0);
        assertFalse(drop.isClaimed(123_456));
    }

    function testFuzz_verifyLeafRejectsAnyOtherLeafWithEmptyProof(bytes32 leaf) public view {
        vm.assume(leaf != ROOT);
        bytes32[] memory proof;
        assertFalse(drop.verifyLeaf(leaf, proof));
    }

    function testFuzz_verifyLeafRejectsRandomProof(bytes32 leaf, bytes32[] calldata proof) public view {
        vm.assume(proof.length > 0);
        // A random sibling list cannot hash to the fixed root except with negligible probability.
        assertFalse(drop.verifyLeaf(leaf, proof));
    }

    // ------------------------------------------------------------------ receive

    function test_receiveAcceptsEthAndEmits() public {
        vm.deal(alice, 1 ether);
        vm.expectEmit(true, false, false, true, address(drop));
        emit TimeLockMerkleDropH20.Received(alice, 0.25 ether);
        vm.prank(alice);
        (bool ok,) = address(drop).call{value: 0.25 ether}("");
        assertTrue(ok);
        assertEq(address(drop).balance, 0.25 ether);
    }

    function test_noFallbackForUnknownSelectors() public {
        (bool ok,) = address(drop).call(abi.encodeWithSignature("pause()"));
        assertFalse(ok, "no pause");
        (ok,) = address(drop).call(abi.encodeWithSignature("upgradeTo(address)", address(1)));
        assertFalse(ok, "no upgrade");
        (ok,) = address(drop).call(abi.encodeWithSignature("mint(address,uint256)", alice, 1));
        assertFalse(ok, "no mint");
    }

    // ------------------------------------------------------------------ sweepAfterExpiry

    function _fund(uint256 amount) internal {
        vm.deal(address(this), amount);
        (bool ok,) = address(drop).call{value: amount}("");
        assertTrue(ok);
    }

    function test_sweepRevertsBeforeUnlock() public {
        _fund(1 ether);
        vm.warp(UNLOCK_AT - 1);
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(TimeLockMerkleDropH20.NotYetExpired.selector, EXPIRES_AT, UNLOCK_AT - 1));
        drop.sweepAfterExpiry(payable(alice));
    }

    function test_sweepRevertsDuringWindow() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT - 1);
        vm.prank(OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(TimeLockMerkleDropH20.NotYetExpired.selector, EXPIRES_AT, EXPIRES_AT - 1)
        );
        drop.sweepAfterExpiry(payable(alice));
        assertEq(address(drop).balance, 1 ether);
    }

    function test_sweepSucceedsExactlyAtExpiry() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT);
        vm.expectEmit(true, false, false, true, address(drop));
        emit TimeLockMerkleDropH20.Swept(alice, 1 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(alice));
        assertEq(address(drop).balance, 0);
        assertEq(alice.balance, 1 ether);
    }

    function test_sweepRevertsForNonOwnerAfterExpiry() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        drop.sweepAfterExpiry(payable(alice));
        // The deployer (factory stand-in in tests) has no power either.
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        drop.sweepAfterExpiry(payable(alice));
    }

    function test_sweepRevertsOnZeroAddress() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH20.ZeroAddress.selector);
        drop.sweepAfterExpiry(payable(address(0)));
    }

    /// @dev Sweeping to the vault itself would emit Swept for the full balance and move nothing.
    function test_sweepRevertsWhenRecipientIsTheVault() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH20.SweepToSelf.selector);
        drop.sweepAfterExpiry(payable(address(drop)));
        assertEq(address(drop).balance, 1 ether);

        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(alice));
        assertEq(alice.balance, 1 ether);
        assertEq(address(drop).balance, 0);
    }

    function test_sweepRevertsWhenEmpty() public {
        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH20.NothingToSweep.selector);
        drop.sweepAfterExpiry(payable(alice));
    }

    function test_sweepRevertsWhenRecipientRejects() public {
        _fund(1 ether);
        RejectingReceiver rejecting = new RejectingReceiver();
        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(TimeLockMerkleDropH20.SweepFailed.selector, address(rejecting), 1 ether));
        drop.sweepAfterExpiry(payable(address(rejecting)));
        assertEq(address(drop).balance, 1 ether, "funds stay until a working recipient is given");
    }

    function test_sweepIsProtectedAgainstReentrancy() public {
        _fund(2 ether);
        // Make the owner a contract that re-enters sweepAfterExpiry from its receive().
        ReenteringOwner impl = new ReenteringOwner();
        vm.etch(OWNER, address(impl).code);
        ReenteringOwner ownerContract = ReenteringOwner(payable(OWNER));
        ownerContract.setDrop(drop, true);

        vm.warp(EXPIRES_AT);
        // Inner call hits the guard; the owner contract bubbles that revert; outer call reports SweepFailed.
        vm.expectRevert(abi.encodeWithSelector(TimeLockMerkleDropH20.SweepFailed.selector, OWNER, 2 ether));
        ownerContract.sweep(payable(OWNER));
        assertEq(address(drop).balance, 2 ether, "nothing left during the failed re-entrant sweep");
    }

    function test_sweepReentrancyGuardErrorIsTheInnerCause() public {
        _fund(1 ether);
        ReenteringOwner impl = new ReenteringOwner();
        vm.etch(OWNER, address(impl).code);
        ReenteringOwner ownerContract = ReenteringOwner(payable(OWNER));
        // Swallow the inner error so the outer sweep completes and the captured error can be read.
        ownerContract.setDrop(drop, false);
        vm.warp(EXPIRES_AT);

        ownerContract.sweep(payable(OWNER));

        assertEq(ownerContract.reentered(), 1, "receive ran exactly once");
        assertEq(
            ownerContract.lastError(),
            abi.encodeWithSelector(ReentrancyGuard.ReentrancyGuardReentrantCall.selector),
            "inner call was stopped by the reentrancy guard"
        );
        assertEq(address(drop).balance, 0, "outer sweep moved the whole balance exactly once");
        assertEq(OWNER.balance, 1 ether);
    }

    function test_sweepAfterExpiryCanRunAgainAfterNewDeposits() public {
        _fund(1 ether);
        vm.warp(EXPIRES_AT + 1 days);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(alice));
        assertEq(alice.balance, 1 ether);

        _fund(0.5 ether);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(bob));
        assertEq(bob.balance, 0.5 ether);
        assertEq(address(drop).balance, 0);
    }

    function testFuzz_sweepGatedStrictlyByExpiry(uint64 ts, uint96 amount) public {
        vm.assume(amount > 0);
        _fund(amount);
        vm.warp(ts);
        vm.prank(OWNER);
        if (ts < EXPIRES_AT) {
            vm.expectRevert(abi.encodeWithSelector(TimeLockMerkleDropH20.NotYetExpired.selector, EXPIRES_AT, ts));
            drop.sweepAfterExpiry(payable(alice));
            assertEq(address(drop).balance, amount);
        } else {
            drop.sweepAfterExpiry(payable(alice));
            assertEq(address(drop).balance, 0);
            assertEq(alice.balance, amount);
        }
    }

    // ------------------------------------------------------------------ ownership (Ownable2Step)

    function test_ownershipTransferIsTwoStep() public {
        vm.prank(OWNER);
        drop.transferOwnership(alice);
        assertEq(drop.owner(), OWNER, "owner unchanged until accepted");
        assertEq(drop.pendingOwner(), alice);

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, bob));
        drop.acceptOwnership();

        vm.prank(alice);
        drop.acceptOwnership();
        assertEq(drop.owner(), alice);

        // New owner can sweep after expiry; old owner cannot.
        _fund(1 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, OWNER));
        drop.sweepAfterExpiry(payable(bob));
        vm.prank(alice);
        drop.sweepAfterExpiry(payable(bob));
        assertEq(bob.balance, 1 ether);
    }

    function test_nonOwnerCannotTransferOwnership() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        drop.transferOwnership(alice);
    }

    /// @dev Renouncing would remove the vault's only ETH exit while receive() keeps accepting ETH.
    function test_renounceOwnershipIsDisabled() public {
        _fund(1 ether);
        vm.prank(OWNER);
        vm.expectRevert(TimeLockMerkleDropH20.RenounceDisabled.selector);
        drop.renounceOwnership();
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH20.RenounceDisabled.selector);
        drop.renounceOwnership();
        assertEq(drop.owner(), OWNER, "owner kept");

        // The exit still works for the owner after expiry.
        vm.warp(EXPIRES_AT);
        vm.prank(OWNER);
        drop.sweepAfterExpiry(payable(alice));
        assertEq(alice.balance, 1 ether);
    }

    function test_renounceStaysDisabledAfterHandover() public {
        vm.prank(OWNER);
        drop.transferOwnership(alice);
        vm.prank(alice);
        drop.acceptOwnership();
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropH20.RenounceDisabled.selector);
        drop.renounceOwnership();
        assertEq(drop.owner(), alice);
    }
}
