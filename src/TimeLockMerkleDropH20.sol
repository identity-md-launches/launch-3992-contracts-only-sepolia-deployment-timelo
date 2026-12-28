// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title TimeLockMerkleDropH20
/// @notice Hour 20 of 24 of the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
///         "Hour 20 — Fourth Inversion Identity: Four Rotations Return Home".
///
///         This is a non-token, time-locked Merkle *claim vault*. It holds no protocol token, mints
///         nothing, charges no fee and has no pause or upgrade path. During a fixed 24-hour window
///         (UNLOCK_AT inclusive to EXPIRES_AT exclusive) anyone holding a leaf of the baked-in Merkle
///         tree and a valid, non-empty proof may record a claim against an index exactly once. The
///         record stores the claimant, the leaf and the claim time, and emits {DropClaimed}.
///
///         The leaf is a bearer credential, verified exactly as given: it is not bound on chain to
///         the index or to the caller (see README, "Assumptions and known properties").
///
///         The only administrative power is {sweepAfterExpiry}: after the window has closed the
///         owner may move any native ETH that was sent to the vault to an address of their choice.
///         Ownership can be handed over in two steps but cannot be renounced.
///
/// @dev    Every parameter is a compile-time constant. The constructor takes no arguments and never
///         reads block.timestamp, so it cannot revert on an empty chain at any time. `symbol()` and
///         `totalSupply()` are informational views only: this contract is not an ERC-20.
contract TimeLockMerkleDropH20 is Ownable2Step, ReentrancyGuard {
    // ---------------------------------------------------------------------------------------------
    // Constants
    // ---------------------------------------------------------------------------------------------

    /// @notice Hour of the 24-hour drop series this vault belongs to.
    uint8 public constant DROP_HOUR = 20;

    /// @notice First second at which claims are accepted: 2026-12-31T13:00:00Z.
    uint64 public constant UNLOCK_AT = 1_798_722_000;

    /// @notice First second at which claims are refused again: 2027-01-01T13:00:00Z.
    ///         Exactly 86 400 seconds (24 hours) after {UNLOCK_AT}.
    uint64 public constant EXPIRES_AT = 1_798_808_400;

    /// @notice Root of the claim Merkle tree. Leaves are verified as given, with
    ///         OpenZeppelin's commutative keccak256 pair hashing.
    bytes32 public constant MERKLE_ROOT = 0xd6eaf8d2ae46faa767fe2d207e521857f598af24b0fc3979da7c368142b8d74a;

    /// @notice Owner of the vault, able to call {sweepAfterExpiry} once the window has closed.
    ///         Baked in because the brief requires a zero-argument constructor.
    address public constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    /// @notice Informational symbol of this drop hour.
    string private constant SYMBOL = "TLMD20";

    // ---------------------------------------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------------------------------------

    /// @dev Packed: `claimant` (20 bytes) and `claimedAt` (8 bytes) share slot 0, `leaf` is slot 1.
    struct ClaimRecord {
        address claimant;
        uint64 claimedAt;
        bytes32 leaf;
    }

    // ---------------------------------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------------------------------

    /// @dev Packed bitmap of claimed indices: word `index / 256`, bit `index % 256`.
    mapping(uint256 => uint256) private _claimedBitMap;

    /// @dev Claim records by index. Empty until the index is claimed.
    mapping(uint256 => ClaimRecord) private _claimRecords;

    /// @notice Number of indices claimed so far.
    uint256 public claimCount;

    // ---------------------------------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------------------------------

    /// @notice Emitted once per claimed index.
    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );

    /// @notice Emitted when native ETH is received by the vault.
    event Received(address indexed from, uint256 amount);

    /// @notice Emitted when the owner sweeps the native ETH balance after expiry.
    event Swept(address indexed to, uint256 amount);

    // ---------------------------------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------------------------------

    /// @notice `claim` was called before {UNLOCK_AT}.
    error NotYetUnlocked(uint64 unlockAt, uint64 nowTimestamp);
    /// @notice `claim` was called at or after {EXPIRES_AT}.
    error DropExpired(uint64 expiresAt, uint64 nowTimestamp);
    /// @notice The index has already been claimed.
    error AlreadyClaimed(uint256 index);
    /// @notice The proof is empty, or the leaf and proof do not verify against {MERKLE_ROOT}.
    error InvalidProof();
    /// @notice `sweepAfterExpiry` was called before {EXPIRES_AT}.
    error NotYetExpired(uint64 expiresAt, uint64 nowTimestamp);
    /// @notice `sweepAfterExpiry` was given the zero address.
    error ZeroAddress();
    /// @notice `sweepAfterExpiry` was given the vault itself, which would move nothing.
    error SweepToSelf();
    /// @notice `sweepAfterExpiry` was called with no ETH to move.
    error NothingToSweep();
    /// @notice The ETH transfer in `sweepAfterExpiry` was refused by the recipient.
    error SweepFailed(address to, uint256 amount);
    /// @notice `renounceOwnership` is disabled: it would strand any ETH held by the vault.
    error RenounceDisabled();

    // ---------------------------------------------------------------------------------------------
    // Construction
    // ---------------------------------------------------------------------------------------------

    /// @dev No arguments, no external calls, no time checks: deployable on an empty chain at any time.
    constructor() Ownable(OWNER) {}

    /// @notice Accepts optional native ETH. Anything received here can only leave through
    ///         {sweepAfterExpiry} once the window has closed.
    receive() external payable {
        emit Received(msg.sender, msg.value);
    }

    // ---------------------------------------------------------------------------------------------
    // Claims
    // ---------------------------------------------------------------------------------------------

    /// @notice Records a claim for `index` with Merkle `leaf` and `proof`.
    /// @dev    Order of checks is fixed by the brief: time lock, expiry, duplicate, proof.
    ///         Effects happen before the event; there are no external calls.
    ///
    ///         An empty proof is always refused. With no siblings `MerkleProof.verify` reduces to
    ///         `leaf == MERKLE_ROOT`, and the root is a public constant, so accepting it would let
    ///         anyone pass the gate without knowing a leaf. {verifyLeaf} stays the plain
    ///         `MerkleProof.verify` the brief asks for and therefore still returns true for
    ///         `(MERKLE_ROOT, [])`; that pair cannot be claimed.
    /// @param index Position in the claim bitmap to mark. Must not have been claimed before.
    /// @param leaf  Leaf hash as it appears in the Merkle tree.
    /// @param proof Sibling hashes from the leaf up to {MERKLE_ROOT}. Must not be empty.
    function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external {
        uint64 nowTs = _now64();
        if (nowTs < UNLOCK_AT) revert NotYetUnlocked(UNLOCK_AT, nowTs);
        if (nowTs >= EXPIRES_AT) revert DropExpired(EXPIRES_AT, nowTs);
        if (isClaimed(index)) revert AlreadyClaimed(index);
        if (proof.length == 0 || !MerkleProof.verify(proof, _root(), leaf)) revert InvalidProof();

        _setClaimed(index);
        _claimRecords[index] = ClaimRecord({claimant: msg.sender, claimedAt: nowTs, leaf: leaf});
        unchecked {
            // Bounded by the number of distinct indices, far below 2**256.
            ++claimCount;
        }

        emit DropClaimed(DROP_HOUR, index, msg.sender, leaf, nowTs);
    }

    // ---------------------------------------------------------------------------------------------
    // Administration
    // ---------------------------------------------------------------------------------------------

    /// @notice Moves the whole native ETH balance to `to`. Owner only, and only once
    ///         `block.timestamp >= EXPIRES_AT`.
    /// @param to Recipient of the balance. Must not be the zero address or the vault itself.
    function sweepAfterExpiry(address payable to) external onlyOwner nonReentrant {
        uint64 nowTs = _now64();
        if (nowTs < EXPIRES_AT) revert NotYetExpired(EXPIRES_AT, nowTs);
        if (to == address(0)) revert ZeroAddress();
        if (to == address(this)) revert SweepToSelf();
        uint256 amount = address(this).balance;
        if (amount == 0) revert NothingToSweep();

        emit Swept(to, amount);
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert SweepFailed(to, amount);
    }

    /// @notice Always reverts. The owner's only power is {sweepAfterExpiry}, the vault's single ETH
    ///         exit; renouncing would strand everything `receive()` holds or later accepts. Use the
    ///         two-step `transferOwnership` / `acceptOwnership` handover instead.
    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

    // ---------------------------------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------------------------------

    /// @notice Informational symbol of this drop hour. This contract is not a token.
    function symbol() external pure returns (string memory) {
        return SYMBOL;
    }

    /// @notice Always zero: nothing is minted by this vault.
    function totalSupply() external pure returns (uint256) {
        return 0;
    }

    /// @notice True while claims are accepted: `UNLOCK_AT <= block.timestamp < EXPIRES_AT`.
    function isWindowOpen() external view returns (bool) {
        return block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT;
    }

    /// @notice Whether `index` has been claimed.
    function isClaimed(uint256 index) public view returns (bool) {
        uint256 word = _claimedBitMap[index >> 8];
        uint256 mask = uint256(1) << (index & 0xff);
        return word & mask == mask;
    }

    /// @notice Claim record for `index`. All fields are zero while the index is unclaimed.
    function claimRecord(uint256 index) external view returns (address claimant, bytes32 leaf, uint64 claimedAt) {
        ClaimRecord storage record = _claimRecords[index];
        return (record.claimant, record.leaf, record.claimedAt);
    }

    /// @notice Whether `leaf` with `proof` verifies against {MERKLE_ROOT}.
    function verifyLeaf(bytes32 leaf, bytes32[] calldata proof) external view returns (bool) {
        return MerkleProof.verify(proof, _root(), leaf);
    }

    // ---------------------------------------------------------------------------------------------
    // Internals
    // ---------------------------------------------------------------------------------------------

    /// @dev Returns {MERKLE_ROOT}. Virtual only so a test harness can substitute a tree whose
    ///      leaves are known; the deployed contract uses the constant.
    function _root() internal view virtual returns (bytes32) {
        return MERKLE_ROOT;
    }

    /// @dev `block.timestamp` as a uint64, saturating instead of truncating. UNLOCK_AT and
    ///      EXPIRES_AT are both below `type(uint64).max`, so comparing the saturated value against
    ///      them gives the same answer as comparing `block.timestamp` itself, for every timestamp.
    function _now64() private view returns (uint64) {
        // casting to 'uint64' is safe because the value was just checked to fit.
        // forge-lint: disable-next-line(unsafe-typecast)
        return block.timestamp > type(uint64).max ? type(uint64).max : uint64(block.timestamp);
    }

    /// @dev Sets the bit for `index` in the packed bitmap.
    function _setClaimed(uint256 index) private {
        _claimedBitMap[index >> 8] |= uint256(1) << (index & 0xff);
    }
}
