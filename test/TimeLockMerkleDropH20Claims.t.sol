// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

import {TimeLockMerkleDropH20} from "../src/TimeLockMerkleDropH20.sol";
import {TimeLockMerkleDropH20Harness} from "./harness/TimeLockMerkleDropH20Harness.sol";
import {Merkle} from "./utils/Merkle.sol";

/// @notice Claim-path tests with a Merkle tree whose leaves are known. The harness only swaps the
///         root; the time constants, bitmap, records, events and errors are the production code.
contract TimeLockMerkleDropH20ClaimsTest is Test {
    using Merkle for bytes32[];

    uint64 internal constant UNLOCK_AT = 1_798_722_000;
    uint64 internal constant EXPIRES_AT = 1_798_808_400;
    uint256 internal constant LEAF_COUNT = 11; // odd on purpose: exercises carried-up nodes

    TimeLockMerkleDropH20Harness internal drop;
    bytes32[] internal leaves;
    bytes32 internal root;
    address[] internal accounts;

    function setUp() public {
        for (uint256 i; i < LEAF_COUNT; ++i) {
            address account = makeAddr(string.concat("claimant", vm.toString(i)));
            accounts.push(account);
            // Typical double-hashed leaf: keccak256(bytes.concat(keccak256(abi.encode(index, account, hour)))).
            leaves.push(keccak256(bytes.concat(keccak256(abi.encode(i, account, uint8(20))))));
        }
        root = leaves.root();
        drop = new TimeLockMerkleDropH20Harness(root);
    }

    function _proof(uint256 i) internal view returns (bytes32[] memory) {
        return leaves.proof(i);
    }

    // ------------------------------------------------------------------ tree helper sanity

    function test_merkleHelperProofsVerifyAgainstHarnessRoot() public view {
        for (uint256 i; i < LEAF_COUNT; ++i) {
            assertTrue(drop.verifyLeaf(leaves[i], _proof(i)), "helper proof must verify");
        }
        assertTrue(drop.MERKLE_ROOT() != root, "harness root differs from the production constant");
    }

    function test_verifyLeafRejectsWrongLeafOrWrongProof() public view {
        assertFalse(drop.verifyLeaf(leaves[1], _proof(0)), "proof for another leaf");
        bytes32[] memory tampered = _proof(0);
        tampered[0] = bytes32(uint256(tampered[0]) ^ 1);
        assertFalse(drop.verifyLeaf(leaves[0], tampered), "tampered sibling");
        bytes32[] memory truncated = new bytes32[](tampered.length - 1);
        for (uint256 i; i < truncated.length; ++i) {
            truncated[i] = _proof(0)[i];
        }
        assertFalse(drop.verifyLeaf(leaves[0], truncated), "truncated proof");
    }

    // ------------------------------------------------------------------ brief: boundary behaviour

    function test_revertsAtUnlockMinusOne() public {
        vm.warp(UNLOCK_AT - 1);
        assertFalse(drop.isWindowOpen());
        vm.prank(accounts[0]);
        vm.expectRevert(abi.encodeWithSelector(TimeLockMerkleDropH20.NotYetUnlocked.selector, UNLOCK_AT, UNLOCK_AT - 1));
        drop.claim(0, leaves[0], _proof(0));
        assertFalse(drop.isClaimed(0));
    }

    function test_validClaimAtUnlock() public {
        vm.warp(UNLOCK_AT);
        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH20.DropClaimed(20, 0, accounts[0], leaves[0], UNLOCK_AT);
        vm.prank(accounts[0]);
        drop.claim(0, leaves[0], _proof(0));

        assertTrue(drop.isClaimed(0));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(0);
        assertEq(claimant, accounts[0]);
        assertEq(leaf, leaves[0]);
        assertEq(claimedAt, UNLOCK_AT);
        assertEq(drop.claimCount(), 1);
    }

    function test_validClaimAtExpiryMinusOne() public {
        vm.warp(EXPIRES_AT - 1);
        vm.expectEmit(true, true, true, true, address(drop));
        emit TimeLockMerkleDropH20.DropClaimed(20, 5, accounts[5], leaves[5], EXPIRES_AT - 1);
        vm.prank(accounts[5]);
        drop.claim(5, leaves[5], _proof(5));
        (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(5);
        assertEq(claimant, accounts[5]);
        assertEq(leaf, leaves[5]);
        assertEq(claimedAt, EXPIRES_AT - 1);
    }

    function test_duplicateClaimReverts() public {
        vm.warp(UNLOCK_AT + 1 hours);
        vm.prank(accounts[2]);
        drop.claim(2, leaves[2], _proof(2));

        // Same caller, same data.
        vm.prank(accounts[2]);
        vm.expectRevert(abi.encodeWithSelector(TimeLockMerkleDropH20.AlreadyClaimed.selector, 2));
        drop.claim(2, leaves[2], _proof(2));

        // Different caller with a different valid leaf, same index: still refused.
        vm.prank(accounts[3]);
        vm.expectRevert(abi.encodeWithSelector(TimeLockMerkleDropH20.AlreadyClaimed.selector, 2));
        drop.claim(2, leaves[3], _proof(3));

        assertEq(drop.claimCount(), 1);
        (address claimant,, uint64 claimedAt) = drop.claimRecord(2);
        assertEq(claimant, accounts[2], "first record is immutable");
        assertEq(claimedAt, UNLOCK_AT + 1 hours);
    }

    function test_duplicateCheckPrecedesProofCheck() public {
        vm.warp(UNLOCK_AT);
        vm.prank(accounts[4]);
        drop.claim(4, leaves[4], _proof(4));
        bytes32[] memory bogus;
        vm.expectRevert(abi.encodeWithSelector(TimeLockMerkleDropH20.AlreadyClaimed.selector, 4));
        drop.claim(4, keccak256("bogus"), bogus);
    }

    function test_revertsAtExpiry() public {
        vm.warp(EXPIRES_AT);
        assertFalse(drop.isWindowOpen());
        vm.prank(accounts[0]);
        vm.expectRevert(abi.encodeWithSelector(TimeLockMerkleDropH20.DropExpired.selector, EXPIRES_AT, EXPIRES_AT));
        drop.claim(0, leaves[0], _proof(0));
        assertFalse(drop.isClaimed(0));
    }

    function test_revertsLongAfterExpiry() public {
        vm.warp(EXPIRES_AT + 365 days);
        vm.expectRevert(
            abi.encodeWithSelector(TimeLockMerkleDropH20.DropExpired.selector, EXPIRES_AT, EXPIRES_AT + 365 days)
        );
        drop.claim(0, leaves[0], _proof(0));
    }

    function test_invalidProofReverts() public {
        vm.warp(UNLOCK_AT);
        vm.prank(accounts[1]);
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        drop.claim(1, leaves[1], _proof(0));

        bytes32[] memory empty;
        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        drop.claim(1, leaves[1], empty);

        vm.expectRevert(TimeLockMerkleDropH20.InvalidProof.selector);
        drop.claim(1, keccak256("outsider"), _proof(1));

        assertFalse(drop.isClaimed(1));
        assertEq(drop.claimCount(), 0);
    }

    // ------------------------------------------------------------------ full window run

    function test_allLeavesClaimableOnceAcrossWindow() public {
        uint64 step = uint64(86_400 / LEAF_COUNT);
        for (uint256 i; i < LEAF_COUNT; ++i) {
            uint64 ts = UNLOCK_AT + step * uint64(i);
            vm.warp(ts);
            vm.prank(accounts[i]);
            drop.claim(i, leaves[i], _proof(i));
            assertTrue(drop.isClaimed(i));
            (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(i);
            assertEq(claimant, accounts[i]);
            assertEq(leaf, leaves[i]);
            assertEq(claimedAt, ts);
        }
        assertEq(drop.claimCount(), LEAF_COUNT);
        for (uint256 i; i < LEAF_COUNT; ++i) {
            vm.prank(accounts[i]);
            vm.expectRevert(abi.encodeWithSelector(TimeLockMerkleDropH20.AlreadyClaimed.selector, i));
            drop.claim(i, leaves[i], _proof(i));
        }
    }

    // ------------------------------------------------------------------ bitmap packing

    function test_bitmapIndicesAcrossWordBoundariesAreIndependent() public {
        vm.warp(UNLOCK_AT);
        uint256[5] memory idx = [uint256(0), 255, 256, 511, type(uint256).max];
        for (uint256 i; i < idx.length; ++i) {
            drop.claim(idx[i], leaves[0], _proof(0));
        }
        for (uint256 i; i < idx.length; ++i) {
            assertTrue(drop.isClaimed(idx[i]));
        }
        assertFalse(drop.isClaimed(1));
        assertFalse(drop.isClaimed(254));
        assertFalse(drop.isClaimed(257));
        assertFalse(drop.isClaimed(510));
        assertFalse(drop.isClaimed(type(uint256).max - 1));
        assertEq(drop.claimCount(), idx.length);
    }

    function testFuzz_claimMarksOnlyItsIndex(uint256 a, uint256 b) public {
        vm.assume(a != b);
        vm.warp(UNLOCK_AT);
        drop.claim(a, leaves[0], _proof(0));
        assertTrue(drop.isClaimed(a));
        assertFalse(drop.isClaimed(b));
        (address claimant,,) = drop.claimRecord(b);
        assertEq(claimant, address(0));
    }

    // ------------------------------------------------------------------ fuzz: time and leaves

    function testFuzz_claimAcceptedOnlyInsideWindow(uint64 ts, uint8 leafSeed, address caller) public {
        vm.assume(caller != address(0));
        uint256 i = uint256(leafSeed) % LEAF_COUNT;
        vm.warp(ts);
        vm.prank(caller);
        if (ts < UNLOCK_AT) {
            vm.expectRevert(abi.encodeWithSelector(TimeLockMerkleDropH20.NotYetUnlocked.selector, UNLOCK_AT, ts));
            drop.claim(i, leaves[i], _proof(i));
        } else if (ts >= EXPIRES_AT) {
            vm.expectRevert(abi.encodeWithSelector(TimeLockMerkleDropH20.DropExpired.selector, EXPIRES_AT, ts));
            drop.claim(i, leaves[i], _proof(i));
        } else {
            drop.claim(i, leaves[i], _proof(i));
            assertTrue(drop.isClaimed(i));
            (address claimant, bytes32 leaf, uint64 claimedAt) = drop.claimRecord(i);
            assertEq(claimant, caller);
            assertEq(leaf, leaves[i]);
            assertEq(claimedAt, ts);
            assertEq(drop.claimCount(), 1);
        }
    }

    function testFuzz_windowInteriorAlwaysAccepts(uint32 offset, uint8 leafSeed) public {
        uint64 ts = UNLOCK_AT + (uint64(offset) % 86_400); // [UNLOCK_AT, EXPIRES_AT - 1]
        uint256 i = uint256(leafSeed) % LEAF_COUNT;
        vm.warp(ts);
        assertTrue(drop.isWindowOpen());
        vm.prank(accounts[i]);
        drop.claim(i, leaves[i], _proof(i));
        assertTrue(drop.isClaimed(i));
    }

    function testFuzz_foreignLeafNeverVerifies(bytes32 leaf, uint8 proofSeed) public view {
        for (uint256 i; i < LEAF_COUNT; ++i) {
            vm.assume(leaf != leaves[i]);
        }
        vm.assume(leaf != root);
        bytes32[] memory p = _proof(uint256(proofSeed) % LEAF_COUNT);
        assertFalse(drop.verifyLeaf(leaf, p));
        bytes32[] memory empty;
        assertFalse(drop.verifyLeaf(leaf, empty));
    }

    function testFuzz_treeOfAnySizeVerifiesAllLeaves(uint8 sizeSeed) public {
        uint256 n = 1 + uint256(sizeSeed) % 64;
        bytes32[] memory l = new bytes32[](n);
        for (uint256 i; i < n; ++i) {
            l[i] = keccak256(abi.encode("leaf", sizeSeed, i));
        }
        TimeLockMerkleDropH20Harness d = new TimeLockMerkleDropH20Harness(l.root());
        vm.warp(UNLOCK_AT + 1);
        for (uint256 i; i < n; ++i) {
            assertTrue(d.verifyLeaf(l[i], l.proof(i)));
            d.claim(i, l[i], l.proof(i));
            assertTrue(d.isClaimed(i));
        }
        assertEq(d.claimCount(), n);
    }
}
