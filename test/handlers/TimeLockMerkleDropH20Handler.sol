// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {TimeLockMerkleDropH20} from "src/TimeLockMerkleDropH20.sol";
import {RecordingSweepReceiver, ForcedEther} from "../utils/SweepActors.sol";

/// @notice Independent model driven through public entry points only; no storage writes to the vault.
/// @dev Expected reverts are caught and compared. Unexpected results set a persistent failure flag,
///      so fail_on_revert=false in the existing project cannot hide a failed handler assertion.
contract TimeLockMerkleDropH20Handler is Test {
    uint64 internal constant UNLOCK = 1_798_722_000;
    uint64 internal constant EXPIRY = 1_798_808_400;
    bytes32 internal constant ROOT = 0xd6eaf8d2ae46faa767fe2d207e521857f598af24b0fc3979da7c368142b8d74a;

    struct ExpectedClaim {
        bool claimed;
        address claimant;
        uint64 claimedAt;
    }

    TimeLockMerkleDropH20 public immutable drop;
    address[3] public actors;
    RecordingSweepReceiver[2] public recipients;
    RecordingSweepReceiver public immutable rejectingRecipient;
    uint256[18] public indices;
    mapping(uint256 => ExpectedClaim) public expectedClaims;

    address public expectedOwner;
    address public expectedPendingOwner;
    uint256 public totalDeposited;
    uint256 public totalSwept;
    uint256[2] public expectedReceived;
    uint256 public expectedClaimCount;
    uint256 public lastTimestamp;
    bool public expired;
    bool public renounced;
    bool public violated;

    // Checked by the deterministic handler exercise, not assumed for every random sequence.
    uint256 public successfulClaims;
    uint256 public rejectedClaims;
    uint256 public successfulSweeps;
    uint256 public rejectedSweeps;
    uint256 public handovers;
    uint256 public ordinaryDeposits;
    uint256 public forcedDeposits;

    constructor(TimeLockMerkleDropH20 drop_) {
        drop = drop_;
        expectedOwner = drop_.owner();
        lastTimestamp = block.timestamp;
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
        _claim(indices[indexSeed % indices.length], actors[actorSeed % actors.length], ROOT);
    }

    function claimInvalid(uint256 indexSeed, uint256 actorSeed) external {
        // Empty proof with zero leaf is deterministically invalid for the fixed, nonzero root.
        _claim(indices[indexSeed % indices.length], actors[actorSeed % actors.length], bytes32(0));
    }

    /// @dev Monotonic time throughout random sequences; exact boundary cases are selected frequently.
    ///      The full-width timestamp defect is separately reproduced, not silently blessed here.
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
        address caller = expectedOwner == address(0) ? actors[0] : expectedOwner;
        _sweep(caller, payable(address(recipients[recipientIndex])), recipientIndex, false);
    }

    function sweepUnauthorized(uint256 actorSeed, uint256 recipientSeed) external {
        uint256 recipientIndex = recipientSeed % recipients.length;
        _sweep(_nonOwner(actorSeed), payable(address(recipients[recipientIndex])), recipientIndex, false);
    }

    function sweepInvalidRecipient(bool useZero) external {
        address payable recipient = useZero ? payable(address(0)) : payable(address(rejectingRecipient));
        address caller = expectedOwner == address(0) ? actors[0] : expectedOwner;
        _sweep(caller, recipient, 0, !useZero);
    }

    function nominateOwner(uint256 candidateSeed, bool authorized) external {
        uint256 candidateIndex = candidateSeed % (actors.length + 1);
        address candidate = candidateIndex == actors.length ? address(0) : actors[candidateIndex];
        address caller = authorized && expectedOwner != address(0) ? expectedOwner : _nonOwner(candidateSeed);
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

    function renounce(bool authorized) external {
        address caller = authorized && expectedOwner != address(0) ? expectedOwner : _nonOwner(0);
        bytes memory expectedError;
        if (caller != expectedOwner) {
            expectedError = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, caller);
        }
        vm.prank(caller);
        (bool ok, bytes memory result) = address(drop).call(abi.encodeCall(drop.renounceOwnership, ()));
        if (_matches(ok, result, expectedError) && ok) {
            expectedOwner = address(0);
            expectedPendingOwner = address(0);
            renounced = true;
        }
    }

    function _claim(uint256 index, address actor, bytes32 leaf) internal {
        bytes memory expectedError;
        uint64 timestamp = uint64(block.timestamp); // Handler's time range is documented above.
        if (block.timestamp < UNLOCK) {
            expectedError = abi.encodeWithSelector(TimeLockMerkleDropH20.NotYetUnlocked.selector, UNLOCK, timestamp);
        } else if (block.timestamp >= EXPIRY) {
            expectedError = abi.encodeWithSelector(TimeLockMerkleDropH20.DropExpired.selector, EXPIRY, timestamp);
        } else if (expectedClaims[index].claimed) {
            expectedError = abi.encodeWithSelector(TimeLockMerkleDropH20.AlreadyClaimed.selector, index);
        } else if (leaf != ROOT) {
            expectedError = abi.encodeWithSelector(TimeLockMerkleDropH20.InvalidProof.selector);
        }
        uint256 balanceBefore = address(drop).balance;
        vm.prank(actor);
        (bool ok, bytes memory result) = address(drop).call(abi.encodeCall(drop.claim, (index, leaf, new bytes32[](0))));
        bool matched = _matches(ok, result, expectedError);
        _check(address(drop).balance == balanceBefore);
        if (matched && ok) {
            expectedClaims[index] = ExpectedClaim(true, actor, timestamp);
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
