// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {TimeLockMerkleDropH20} from "src/TimeLockMerkleDropH20.sol";
import {KnownDropTree} from "../utils/KnownDropTree.sol";
import {RecordingSweepReceiver, ForcedEther} from "../utils/SweepActors.sol";

/// @notice Independent model driven through public entry points only; no storage writes to the vault.
/// @dev Expected reverts are caught and compared. Unexpected results set a persistent failure flag,
///      so fail_on_revert=false in the existing project cannot hide a failed handler assertion.
contract TimeLockMerkleDropH20Handler is Test {
    uint64 internal constant UNLOCK = 1_798_722_000;
    uint64 internal constant EXPIRY = 1_798_808_400;

    struct ExpectedClaim {
        bool claimed;
        address claimant;
        uint64 claimedAt;
        bytes32 leaf;
    }

    TimeLockMerkleDropH20 public immutable drop;
    address[3] public actors;
    RecordingSweepReceiver[2] public recipients;
    RecordingSweepReceiver public immutable rejectingRecipient;
    uint256[18] public indices;
    mapping(uint256 => ExpectedClaim) public expectedClaims;
    bytes32 internal root;
    bytes32[] internal leaves;
    bytes32[][] internal proofs;

    address public expectedOwner;
    address public expectedPendingOwner;
    uint256 public totalDeposited;
    uint256 public totalSwept;
    uint256[2] public expectedReceived;
    uint256 public expectedClaimCount;
    uint256 public lastTimestamp;
    bool public expired;
    bool public violated;

    // Checked by the deterministic handler exercise, not assumed for every random sequence.
    uint256 public successfulClaims;
    uint256 public rejectedClaims;
    uint256 public successfulSweeps;
    uint256 public rejectedSweeps;
    uint256 public rejectedRenounces;
    uint256 public handovers;
    uint256 public ordinaryDeposits;
    uint256 public forcedDeposits;

    constructor(TimeLockMerkleDropH20 drop_) {
        drop = drop_;
        expectedOwner = drop_.owner();
        lastTimestamp = block.timestamp;
        root = KnownDropTree.root();
        for (uint256 i; i < KnownDropTree.COUNT; ++i) {
            leaves.push(KnownDropTree.leaf(i));
            proofs.push(KnownDropTree.proof(i));
        }
        actors = [makeAddr("invariant-alice"), makeAddr("invariant-bob"), makeAddr("invariant-carol")];
        recipients[0] = new RecordingSweepReceiver();
        recipients[1] = new RecordingSweepReceiver();
        rejectingRecipient = new RecordingSweepReceiver();
        rejectingRecipient.setRejecting(true);
        indices = [
            uint256(0),
            1,
            2,
            254,
            255,
            256,
            257,
            510,
            511,
            512,
            513,
            (uint256(1) << 128) - 1,
            uint256(1) << 128,
            (uint256(1) << 248) - 1,
            uint256(1) << 248,
            type(uint256).max - 256,
            type(uint256).max - 1,
            type(uint256).max
        ];
    }

    function deposit(uint256 amountSeed, uint256 actorSeed) external {
        uint256 amount = bound(amountSeed, 0, 100 ether);
        address actor = actors[actorSeed % actors.length];
        vm.deal(actor, actor.balance + amount);
        vm.prank(actor);
        (bool ok,) = address(drop).call{value: amount}("");
        _check(ok);
        if (ok) {
            totalDeposited += amount;
            ++ordinaryDeposits;
        }
    }

    function forceDeposit(uint256 amountSeed) external {
        uint256 amount = bound(amountSeed, 0, 100 ether);
        vm.deal(address(this), amount);
        new ForcedEther{value: amount}(payable(address(drop)));
        totalDeposited += amount;
        ++forcedDeposits;
    }

    function claimValid(uint256 indexSeed, uint256 actorSeed) external {
        uint256 i = (actorSeed / actors.length) % leaves.length;
        _claim(indices[indexSeed % indices.length], actors[actorSeed % actors.length], leaves[i], proofs[i], true);
    }

    function claimInvalid(uint256 indexSeed, uint256 actorSeed, uint256 kindSeed) external {
        uint256 kind = kindSeed % 4;
        bytes32 leaf; // kind 0: zero leaf with a real proof
        bytes32[] memory proof = proofs[0];
        if (kind == 1) {
            leaf = leaves[1]; // a real leaf with another leaf's proof
        } else if (kind == 2) {
            leaf = leaves[0]; // a real leaf with no proof
            proof = new bytes32[](0);
        } else if (kind == 3) {
            leaf = root; // satisfies MerkleProof.verify, but the root is public and not a leaf
            proof = new bytes32[](0);
        }
        _claim(indices[indexSeed % indices.length], actors[actorSeed % actors.length], leaf, proof, false);
    }

    /// @dev Monotonic time throughout random sequences; exact boundary cases are selected frequently.
    ///      Timestamps that no longer fit in uint64 are covered by the stateless tests.
    function advanceTime(uint256 modeSeed, uint256 stepSeed) external {
        uint256 mode = modeSeed % 6;
        uint256 currentTime = vm.getBlockTimestamp();
        uint256 next;
        if (mode == 0) next = currentTime + bound(stepSeed, 0, 6 hours);
        else if (mode == 1) next = UNLOCK - 1;
        else if (mode == 2) next = UNLOCK;
        else if (mode == 3) next = EXPIRY - 1;
        else if (mode == 4) next = EXPIRY;
        else next = EXPIRY + bound(stepSeed, 0, 30 days);
        if (next > EXPIRY + 30 days) next = EXPIRY + 30 days;
        if (next > currentTime) vm.warp(next);
        uint256 observedTime = vm.getBlockTimestamp();
        _check(observedTime >= lastTimestamp);
        lastTimestamp = observedTime;
        if (observedTime >= EXPIRY) expired = true;
    }

    function sweepOwner(uint256 recipientSeed) external {
        uint256 recipientIndex = recipientSeed % recipients.length;
        _sweep(expectedOwner, payable(address(recipients[recipientIndex])), recipientIndex, false);
    }

    function sweepUnauthorized(uint256 actorSeed, uint256 recipientSeed) external {
        uint256 recipientIndex = recipientSeed % recipients.length;
        _sweep(_nonOwner(actorSeed), payable(address(recipients[recipientIndex])), recipientIndex, false);
    }

    function sweepInvalidRecipient(uint256 kindSeed) external {
        uint256 kind = kindSeed % 3;
        address payable recipient = payable(address(0));
        if (kind == 1) recipient = payable(address(drop));
        else if (kind == 2) recipient = payable(address(rejectingRecipient));
        _sweep(expectedOwner, recipient, 0, kind == 2);
    }

    function nominateOwner(uint256 candidateSeed, bool authorized) external {
        uint256 candidateIndex = candidateSeed % (actors.length + 1);
        address candidate = candidateIndex == actors.length ? address(0) : actors[candidateIndex];
        address caller = authorized ? expectedOwner : _nonOwner(candidateSeed);
        bytes memory expectedError;
        if (caller != expectedOwner) {
            expectedError = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, caller);
        }
        vm.prank(caller);
        (bool ok, bytes memory result) = address(drop).call(abi.encodeCall(drop.transferOwnership, (candidate)));
        if (_matches(ok, result, expectedError) && ok) expectedPendingOwner = candidate;
    }

    function acceptOwner(uint256 actorSeed, bool usePendingOwner) external {
        address caller = usePendingOwner && expectedPendingOwner != address(0)
            ? expectedPendingOwner
            : actors[actorSeed % actors.length];
        bytes memory expectedError;
        if (caller != expectedPendingOwner) {
            expectedError = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, caller);
        }
        vm.prank(caller);
        (bool ok, bytes memory result) = address(drop).call(abi.encodeCall(drop.acceptOwnership, ()));
        if (_matches(ok, result, expectedError) && ok) {
            expectedOwner = caller;
            expectedPendingOwner = address(0);
            ++handovers;
        }
    }

    /// @dev Refused for everyone, the owner included; ownership and any nomination stay as they were.
    function renounce(bool authorized) external {
        vm.prank(authorized ? expectedOwner : _nonOwner(0));
        (bool ok, bytes memory result) = address(drop).call(abi.encodeCall(drop.renounceOwnership, ()));
        _matches(ok, result, abi.encodeWithSelector(TimeLockMerkleDropH20.RenounceDisabled.selector));
        if (!ok) ++rejectedRenounces;
    }

    function _claim(uint256 index, address actor, bytes32 leaf, bytes32[] memory proof, bool validProof) internal {
        bytes memory expectedError;
        uint64 timestamp = uint64(block.timestamp); // Handler's time range is documented above.
        if (block.timestamp < UNLOCK) {
            expectedError = abi.encodeWithSelector(TimeLockMerkleDropH20.NotYetUnlocked.selector, UNLOCK, timestamp);
        } else if (block.timestamp >= EXPIRY) {
            expectedError = abi.encodeWithSelector(TimeLockMerkleDropH20.DropExpired.selector, EXPIRY, timestamp);
        } else if (expectedClaims[index].claimed) {
            expectedError = abi.encodeWithSelector(TimeLockMerkleDropH20.AlreadyClaimed.selector, index);
        } else if (!validProof) {
            expectedError = abi.encodeWithSelector(TimeLockMerkleDropH20.InvalidProof.selector);
        }
        uint256 balanceBefore = address(drop).balance;
        vm.prank(actor);
        (bool ok, bytes memory result) = address(drop).call(abi.encodeCall(drop.claim, (index, leaf, proof)));
        bool matched = _matches(ok, result, expectedError);
        _check(address(drop).balance == balanceBefore);
        if (matched && ok) {
            expectedClaims[index] = ExpectedClaim(true, actor, timestamp, leaf);
            ++expectedClaimCount;
            ++successfulClaims;
        } else if (!ok) {
            ++rejectedClaims;
        }
    }

    function _sweep(address caller, address payable recipient, uint256 recipientIndex, bool rejects) internal {
        bytes memory expectedError;
        uint256 amount = totalDeposited - totalSwept;
        if (caller != expectedOwner) {
            expectedError = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, caller);
        } else if (block.timestamp < EXPIRY) {
            expectedError =
                abi.encodeWithSelector(TimeLockMerkleDropH20.NotYetExpired.selector, EXPIRY, uint64(block.timestamp));
        } else if (recipient == address(0)) {
            expectedError = abi.encodeWithSelector(TimeLockMerkleDropH20.ZeroAddress.selector);
        } else if (recipient == address(drop)) {
            expectedError = abi.encodeWithSelector(TimeLockMerkleDropH20.SweepToSelf.selector);
        } else if (amount == 0) {
            expectedError = abi.encodeWithSelector(TimeLockMerkleDropH20.NothingToSweep.selector);
        } else if (rejects) {
            expectedError = abi.encodeWithSelector(TimeLockMerkleDropH20.SweepFailed.selector, recipient, amount);
        }
        vm.prank(caller);
        (bool ok, bytes memory result) = address(drop).call(abi.encodeCall(drop.sweepAfterExpiry, (recipient)));
        if (_matches(ok, result, expectedError) && ok) {
            totalSwept += amount;
            expectedReceived[recipientIndex] += amount;
            ++successfulSweeps;
        } else if (!ok) {
            ++rejectedSweeps;
        }
    }

    function _matches(bool ok, bytes memory result, bytes memory expectedError) internal returns (bool matches) {
        matches = ok == (expectedError.length == 0) && keccak256(result) == keccak256(expectedError);
        _check(matches);
    }

    function _check(bool condition) internal {
        if (!condition) violated = true;
    }

    function _nonOwner(uint256 seed) internal view returns (address actor) {
        uint256 index = seed % actors.length;
        actor = actors[index];
        if (actor == expectedOwner) actor = actors[(index + 1) % actors.length];
    }
}
