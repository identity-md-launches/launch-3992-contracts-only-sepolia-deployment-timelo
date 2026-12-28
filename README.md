# TimeLockMerkleDropH20 — Hour 20 of the #simsanta Time-Lock Merkle Drop

Contracts-only Sepolia deployment of **TimeLockMerkleDropH20** (symbol `TLMD20`), hour 20 of 24 in the
Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
*"Hour 20 — Fourth Inversion Identity: Four Rotations Return Home"*.

It is a **non-token, time-locked Merkle claim vault**. It holds no protocol token, mints nothing, has
no fee, no pause and no upgrade path. During a fixed 24-hour window anyone holding a leaf of the baked-in
Merkle tree and a valid, non-empty proof can record a claim against an index exactly once. The only
administrative power is a post-expiry sweep of any native ETH that happened to be sent to the vault.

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
| `OWNER` | `0x293a101C65A367263141E0F354f1c6fCD190CEf3` | The launch's `$owner`, as given to the build by the launch terms (the owner the request named, else the wallet that paid). Baked in because the brief requires a zero-argument constructor, so it cannot be passed as `$owner` in the manifest. Never the factory (`msg.sender`) or `tx.origin`. |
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
4. `proof.length == 0`, or `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` fails → `InvalidProof()`

On success it sets the bit, stores `(msg.sender, leaf, uint64(block.timestamp))`, increments `claimCount`
and emits `DropClaimed(uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt)`.

`sweepAfterExpiry(address payable to)`: owner only, `nonReentrant`, reverts `NotYetExpired` before
`EXPIRES_AT`, `ZeroAddress` for `to == 0`, `SweepToSelf` for `to == address(vault)` (it would emit `Swept`
and move nothing), `NothingToSweep` when the balance is zero and `SweepFailed` when the recipient refuses
ETH. The event `Swept(to, amount)` is emitted before the transfer. `receive()` accepts ETH and emits
`Received(from, amount)`.

`renounceOwnership()` always reverts with `RenounceDisabled()`: the sweep is the vault's only ETH exit and
`receive()` cannot be switched off, so renouncing could only strand value. Ownership moves through the
two-step `transferOwnership` / `acceptOwnership`.

All time checks behave identically for every `uint256` timestamp: `claim` and `sweepAfterExpiry` use a
saturating (not truncating) 64-bit view of `block.timestamp`, so they agree with `isWindowOpen()` even for
values at or above 2**64 (unreachable on a real chain, where block headers carry 64-bit timestamps).

## Assumptions and known properties

- **Empty proofs are refused; the tree must have at least two leaves.** With OpenZeppelin `MerkleProof`,
  an empty proof verifies exactly when `leaf == MERKLE_ROOT`, and the root is a public constant. `claim`
  therefore reverts `InvalidProof()` for every empty proof, so nobody can pass the gate without a real leaf.
  Two consequences to know:
  - `verifyLeaf(MERKLE_ROOT, [])` still returns `true`, because the brief defines `verifyLeaf` as exactly
    `MerkleProof.verify(proof, MERKLE_ROOT, leaf)`. That pair is not claimable. Front ends should treat an
    empty proof as invalid.
  - If the hour-20 tree behind `MERKLE_ROOT` has a **single leaf** (leaf == root, empty proof), **no claim
    can ever succeed** on this contract. The leaves are not in this repository, so this could not be checked
    here: the requester must confirm the tree has two or more leaves before launch.
- **The leaf is a bearer credential, verified as given (open decision for the requester).** The brief
  specifies `claim(index, leaf, proof)` with `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` on the raw leaf
  and exactly four checks. The contract does not bind `leaf` to `index` or to `msg.sender`, does not hash
  the leaf, and does not remember used leaves. Therefore, by design:
  - any holder of a valid `(leaf, proof)` can record it at any unclaimed index, and at several indices;
    `claimCount` counts claimed indices, not leaves, and is not bounded by the tree size;
  - claim calldata is visible in the mempool and reusable by anyone: whoever submits first becomes
    `claimRecord(index).claimant`; the displaced holder can still record the same leaf at another index;
  - a published proof reveals the sibling leaf and its proof, and an interior node with the rest of the path
    verifies like a leaf (the root itself is excluded by the empty-proof rule above).

  So `isClaimed(index)`, `claimRecord(index)` and `claimCount` mean "someone presented a node of the tree
  here first", not "the entitled holder of this index claimed". The vault pays nothing out, so no funds are
  at risk, but a squatted index cannot be reset. Both properties are pinned by tests named
  `test_documentedProperty_*`. Binding on chain (for example requiring
  `leaf == keccak256(bytes.concat(keccak256(abi.encode(index, msg.sender))))`) would close all of this, but
  only works if the tree behind `MERKLE_ROOT` was built from that exact preimage. The brief gives neither
  the leaves nor their encoding, and a guessed encoding would make every claim revert, so this was **not**
  changed. If the requester wants on-chain binding they must state the leaf preimage; otherwise the off-chain
  indexer must (1) accept a `DropClaimed` only if its `leaf` is in the published leaf set, (2) check that the
  `index` and `claimant` are the ones expected for that leaf, and (3) count each leaf once.
- **Claim order is as specified**: time checks come before the duplicate check, which comes before the proof
  check. A caller with a bad proof outside the window sees the time error, not `InvalidProof`.
- **Owner powers** are limited to `sweepAfterExpiry` plus the `Ownable2Step` handover (`transferOwnership`
  + `acceptOwnership`). `renounceOwnership` is disabled. Whoever controls `OWNER` directs every wei sent to
  the vault after expiry; it has no power over claims.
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
- Confirm the tree has **at least two leaves**. A single-leaf tree is not claimable (empty proofs are refused).
- Confirm `UNLOCK_AT` / `EXPIRES_AT` against the published schedule.
- Confirm `OWNER` is the wallet that should receive control of the post-expiry sweep. It is a constant; after
  deployment it can only be changed by that wallet through the two-step handover.
- Decide whether the bearer-leaf property above is acceptable. If not, supply the leaf preimage so `claim`
  can bind the leaf to `(index, msg.sender)` before launch; nothing can be changed after deployment.

After launch (no setters exist; nothing to configure on chain):

- Serve `(index, leaf, proof)` to claimants and have the front end call `isWindowOpen()` and
  `isClaimed(index)` before submitting.
- Index `DropClaimed` events and validate each one against the published leaf set: the `leaf` must be a
  real leaf, at its expected `index`, from its expected `claimant`, counted once.
- After `EXPIRES_AT`, the owner may call `sweepAfterExpiry(to)` from the owner address if any ETH arrived.
  It can be called again whenever new ETH arrives. Ownership handover is two-step and cannot be renounced.

## Verification

```sh
forge build
FOUNDRY_FUZZ_SEED=0x52e50cd73914ac772d48b09d6c828f358cd6b88679600f78ba1453ba021fa12e forge test
forge fmt --check
```

Result on this machine with forge 1.9.0 / solc 0.8.26: 63 tests pass (41 production, 22 claim-path), including
fuzz tests at 512 runs and `vm.warp` boundary tests at `UNLOCK_AT - 1`, `UNLOCK_AT`, `EXPIRES_AT - 1` and
`EXPIRES_AT`. Successful claims are exercised on a known tree through a test-only harness that overrides
only the root; on the production root the leaves are not known here, so those tests cover constants, time
gating, rejection paths, sweep and ownership. The protected deployment probe's checks (zero-argument
CREATE2 deployment, EIP-170 size, no DELEGATECALL / CALLCODE / SELFDESTRUCT) were rehearsed locally against
the built code and passed. Slither was not available on this machine and did not run.

## Revision history

Second round, after independent review:

- `claim` refuses empty proofs, so the public root can no longer be claimed as a "leaf" by anyone.
- `renounceOwnership` reverts (`RenounceDisabled`); it could only strand ETH.
- `sweepAfterExpiry` refuses the vault itself as recipient (`SweepToSelf`).
- Time checks saturate instead of truncating `block.timestamp` to 64 bits.
- The bearer-leaf property (leaf not bound to index or caller) is unchanged because the brief specifies it
  and the leaf encoding is unknown; it is documented above as an open decision and pinned by tests.
