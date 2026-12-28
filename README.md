# TimeLockMerkleDropH20 — Hour 20 of the #simsanta Time-Lock Merkle Drop

Contracts-only Sepolia deployment of **TimeLockMerkleDropH20** (symbol `TLMD20`), hour 20 of 24 in the
Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
*"Hour 20 — Fourth Inversion Identity: Four Rotations Return Home"*.

It is a **non-token, time-locked Merkle claim vault**. It holds no protocol token, mints nothing, has
no fee, no pause and no upgrade path. During a fixed 24-hour window anyone holding a leaf of the baked-in
Merkle tree and a valid proof can record a claim against an index exactly once. The only administrative
power is a post-expiry sweep of any native ETH that happened to be sent to the vault.

## Layout

| Path | Purpose |
| --- | --- |
| `src/TimeLockMerkleDropH20.sol` | The single launched contract. |
| `script/DeployTimeLockMerkleDropH20.s.sol` | Reference zero-argument deployment; `deploy()` is called directly by tests. Not used by the launch. |
| `test/TimeLockMerkleDropH20.t.sol` | Tests against the production contract: constants, construction, window, sweep gating, reentrancy, ownership. |
| `test/TimeLockMerkleDropH20Claims.t.sol` | Claim-path tests against a known Merkle tree (via a test-only harness that swaps only the root). |
| `test/harness/`, `test/utils/` | Test harness and a minimal Merkle tree builder compatible with OpenZeppelin `MerkleProof`. |
| `lib/forge-std` (1.11.0), `lib/openzeppelin-contracts` (5.4.0) | Vendored as ordinary files, no submodules. |

## Deployment parameters

Everything is a compile-time constant. The constructor takes **zero arguments**, performs no external
call and never reads `block.timestamp`, so it deploys on an empty chain at any time.

| Constant | Value | Meaning |
| --- | --- | --- |
| `DROP_HOUR` | `20` | Hour of the 24-hour series. |
| `UNLOCK_AT` | `1798722000` | 2026-12-31T13:00:00Z, first second claims are accepted. |
| `EXPIRES_AT` | `1798808400` | 2027-01-01T13:00:00Z, first second claims are refused again. Exactly 86 400 s after `UNLOCK_AT`. |
| `MERKLE_ROOT` | `0xd6eaf8d2ae46faa767fe2d207e521857f598af24b0fc3979da7c368142b8d74a` | Root of the claim tree. |
| `OWNER` | `0x293a101C65A367263141E0F354f1c6fCD190CEf3` | Launch owner. Baked in because the brief requires a zero-argument constructor. |
| `symbol()` | `"TLMD20"` | Informational only; this is not an ERC-20. |
| `totalSupply()` | `0` | Informational only; nothing is ever minted. |

Launch facts (decided by the launch, not open): chain Sepolia (11155111), a single application contract,
no token, pool or distributor. `launch.json` is written by the manifest step, not by this repository. The
expected manifest entry is `TimeLockMerkleDropH20` with an empty `constructorArgs` list.

## Interface

Views:

- `isWindowOpen()` → `block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT`
- `isClaimed(uint256 index)` → whether the bit for `index` is set in the packed bitmap
- `claimRecord(uint256 index)` → `(address claimant, bytes32 leaf, uint64 claimedAt)`, all zero while unclaimed
- `verifyLeaf(bytes32 leaf, bytes32[] proof)` → `MerkleProof.verify(proof, MERKLE_ROOT, leaf)`
- `claimCount()` → number of indices claimed so far
- `owner()`, `pendingOwner()` from OpenZeppelin `Ownable2Step`

`claim(uint256 index, bytes32 leaf, bytes32[] proof)` checks, in this order:

1. `block.timestamp < UNLOCK_AT` → `NotYetUnlocked(unlockAt, now)`
2. `block.timestamp >= EXPIRES_AT` → `DropExpired(expiresAt, now)`
3. `isClaimed(index)` → `AlreadyClaimed(index)`
4. proof fails → `InvalidProof()`

On success it sets the bit, stores `(msg.sender, leaf, uint64(block.timestamp))`, increments `claimCount`
and emits `DropClaimed(uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt)`.

`sweepAfterExpiry(address payable to)`: owner only, `nonReentrant`, reverts `NotYetExpired` before
`EXPIRES_AT`, `ZeroAddress` for `to == 0`, `NothingToSweep` when the balance is zero and `SweepFailed` when
the recipient refuses ETH. The event `Swept(to, amount)` is emitted before the transfer. `receive()` accepts
ETH and emits `Received(from, amount)`.

## Assumptions and known properties

- **The leaf is verified as given.** The contract does not bind `leaf` to `index` or to `msg.sender`;
  the brief specifies `verifyLeaf(leaf, proof)` on the raw leaf. Any holder of any valid leaf can therefore
  record it against any unclaimed index, and whoever submits first wins the index (claims are visible in the
  mempool and can be front-run). The off-chain indexer that reads `DropClaimed` must check that the stored
  `leaf` is the leaf expected for that `index` and claimant. Since the vault pays nothing out, an incorrect
  record costs nothing on chain.
- **Root-as-leaf.** With OpenZeppelin `MerkleProof`, a one-node tree verifies trivially: `leaf == MERKLE_ROOT`
  with an empty proof passes. This is inherent to the requested `verify(proof, MERKLE_ROOT, leaf)` and
  is covered by tests (it is also how the production success path is exercised without the private leaves).
  The indexer should reject records whose `leaf` equals the root unless the tree really has one leaf. Build
  the tree with double-hashed leaves (`keccak256(bytes.concat(keccak256(abi.encode(...))))`) so no leaf can
  collide with an internal node.
- **Claim order is as specified**: time checks come before the duplicate check, which comes before the proof
  check. A caller with a bad proof outside the window sees the time error, not `InvalidProof`.
- **Owner powers** are limited to `sweepAfterExpiry` plus the `Ownable2Step` handover (`transferOwnership`
  + `acceptOwnership`) and `renounceOwnership`. Renouncing permanently disables the sweep and strands any ETH.
- **ETH is optional.** The vault holds ETH only if someone sends it. Nothing in the drop requires funding.
- **Timestamps.** The window is defined on `block.timestamp`, which a validator can nudge by a few seconds.
  At a 24-hour scale this is immaterial, and it is what the brief specifies.
- **Compiler.** The brief names Solidity 0.8.24; the contract is written against that feature set
  (`pragma solidity ^0.8.24`). `foundry.toml` pins `solc = "0.8.26"` because the protected floor tests
  are written for exactly 0.8.26 and must compile in the same tree. EVM version `cancun`, optimizer 200 runs,
  `bytecode_hash = "none"`. Deployed runtime is about 3 KB, well under EIP-170.
- **Not an audit.** Tests passing is not a security review. The contract holds no user funds by design, but an
  independent adversarial review is still recommended before the owner relies on the claim records.

## Operational responsibilities

Before launch:

- Confirm `MERKLE_ROOT` matches the tree the cee.wtf indexer serves for hour 20, built with
  commutative keccak256 pair hashing (OpenZeppelin `StandardMerkleTree` or equivalent).
- Confirm `UNLOCK_AT` / `EXPIRES_AT` against the published schedule.

After launch (no setters exist; nothing to configure on chain):

- Serve `(index, leaf, proof)` to claimants and have the front end call `isWindowOpen()` and
  `isClaimed(index)` before submitting.
- Index `DropClaimed` events and validate each stored `leaf` against the expected leaf for its `index`.
- After `EXPIRES_AT`, the owner may call `sweepAfterExpiry(to)` from the owner address if any ETH arrived.
  It can be called again whenever new ETH arrives. Ownership handover is two-step.

## Verification

```sh
forge build
FOUNDRY_FUZZ_SEED=0x52e50cd73914ac772d48b09d6c828f358cd6b88679600f78ba1453ba021fa12e forge test
forge fmt --check
```

Result on this machine with forge 1.9.0 / solc 0.8.26: 51 tests pass (34 production, 17 claim-path), including
fuzz tests at 512 runs and `vm.warp` boundary tests at `UNLOCK_AT - 1`, `UNLOCK_AT`, `EXPIRES_AT - 1` and
`EXPIRES_AT`. The protected deployment probe (`Contracts.protected.t.sol`) was rehearsed locally against the
built init code and passed. Slither was not available on this machine and did not run.
