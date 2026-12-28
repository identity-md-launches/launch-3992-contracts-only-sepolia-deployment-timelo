# TimeLockMerkleDropH20 test coverage

This contribution extends the accepted tests without changing the application, deployment script,
dependencies, or Foundry configuration. Constructor tests deploy the production contract. Tests that
need a claim to succeed use the existing harness, which overrides only the Merkle root.

## Run

The dependencies already in `lib/` are sufficient; these tests require no downloads, RPC, fork, or FFI.

```sh
forge build
FOUNDRY_FUZZ_SEED=0x52e50cd73914ac772d48b09d6c828f358cd6b88679600f78ba1453ba021fa12e forge test
```

To keep generated build outputs within the allowed scratch directory:

```sh
forge build --offline --out test/scratch/out --cache-path test/scratch/cache
FOUNDRY_FUZZ_SEED=0x52e50cd73914ac772d48b09d6c828f358cd6b88679600f78ba1453ba021fa12e forge test --offline --out test/scratch/out --cache-path test/scratch/cache
```

All submitted test dependencies are outside `test/scratch/`. Deleting that directory before compiling
does not remove any required test source. Inline settings change only run counts and invariant depth:
1,000 runs for each new stateless fuzz test, and 256 invariant runs with depth 128.

## Added files

| File | Coverage |
| --- | --- |
| `TimeLockMerkleDropH20Adversarial.t.sol` | Full-width constructor timestamps; exact event ABI; all 256 bitmap bits; adjacent words and large indices; failed-claim rollback; duplicate and expiry precedence; nonpayable claims and zero payouts; sweep conservation; forced ETH and one wei; rejected-recipient recovery; sender versus origin; pending-owner permissions; claim persistence after sweeping; reentrancy with an authorized callback and a refunded balance. |
| `TimeLockMerkleDropH20Invariant.t.sol` | Four invariants checked across random call sequences, plus a deterministic sequence demonstrating that the handler reaches successful and failing operations. |
| `handlers/TimeLockMerkleDropH20Handler.sol` | Three claimant/donor actors; two accepting recipients and a rejecting recipient; ordinary and forced deposits; claims; monotonic time; owner and unauthorized sweeps; ownership nomination, acceptance, and refused renunciation. |
| `TimeLockMerkleDropH20WalletGas.t.sol` | Supplied wallet-gas helper applied to three sweep scenarios and three claim storage states. |
| `utils/KnownDropTree.sol` | Five-leaf public tree used for successful claims. |
| `utils/WalletGas.sol` | Complete helper copied from the supplied Foundry reference. |
| `utils/SweepActors.sol` | Storage-writing/rejecting recipient, refunding reentrant owner, and constructor-only forced-ETH fixture. These are test contracts, not deployed applications. |

## Properties and their basis

The supplied Pashov discovery guides were applied locally, using the Trail of Bits guidance to avoid
vacuous tests and generate meaningful valid and invalid inputs. The following is the resulting
coverage map; no separate agents or external analysis service were used.

| Discovery pass | Property | Basis and test location |
| --- | --- | --- |
| Conservation | Vault ETH plus cumulative sweeps equals cumulative deposits; each recipient receives exactly the modeled payment; `claimCount` equals distinct successful indices. | Exact accounting identities over `receive()`, `claim()`, and `sweepAfterExpiry()`. Checked by the ETH and claim-record invariants. |
| Round trips and narrowing | Repeated deposit/sweep cycles transfer every wei, including one wei and forced ETH; constructor deployment accepts full-width timestamps. Narrowing time before comparison must not alter expiry semantics. | Zero-fee whole-balance sweep in the brief; `_now64()` in the source. Amount, sweep-time and constructor fuzz tests use the full timestamp range. There are no shares, prices, or rounding conversions to invent tests for. |
| State transitions | Claim flags never clear; records keep the first claimant/time; failed calls do not consume indices; count equals the independent record model; expiry precedes duplicate/proof checks. | Brief's claim order and one claim per index; `claim()`, `isClaimed()` and `claimRecord()`. Unit, fuzz, and record/model invariants. |
| Adversarial flows | Unauthorized/pending owners cannot sweep; refused transfers preserve funds and permit a later retry; a reentrant owner cannot sweep a refunded wei; the guard resets after success or revert. | Owner-only guarded `sweepAfterExpiry()`. Exact revert data, callback state, balances, and recovery are asserted. |
| Protocol type | The claim vault remains a non-token with zero supply and fixed metadata; no funds leave before expiry; the window does not reopen as modeled time advances. | Brief's non-token, fixed-window guarantees; the view functions. Metadata/window and ETH invariants, plus nonpayable/zero-payout tests. |

The handler uses independent records rather than reimplementing the bitmap. Its 18 tracked indices
cover zero, same-word neighbors, the 255/256 and 511/512 boundaries, large words, and `uint256.max`.
Separate stateless tests fuzz the full `uint256` index range. Expected claim records are derived from
successful inputs and their call timestamps. ETH ghosts are derived from inputs and the expected
ledger; payments are checked against actual vault and recipient balances and callback accounting.

Expected failures are captured with low-level calls and checked against complete encoded errors.
Unexpected outcomes set a persistent `violated` flag checked by an invariant. They cannot silently
disappear because the repository has `fail_on_revert = false`. The handler's deterministic exercise
checks counters for successful claims/sweeps, rejected calls, forced/ordinary deposits, and handover.
Random sequences are not required to perform an arbitrary minimum number of successful actions.

Time in the invariant campaign advances monotonically from two seconds before unlock through up to
30 days after expiry, with explicit boundary choices. Renouncing ownership is attempted by the owner and
by others; it must always revert, keep any pending nomination, and leave the ETH recoverable. Invalid
claims try a zero leaf, another leaf's proof, a real leaf with no proof, and the public root with no proof.
Invalid sweeps try the zero address, the vault itself, and a recipient that refuses ETH.

## Wallet gas and reentrancy

The supplied helper snapshots state and compares return data and all recorded events at the smallest
successful gas allowance versus gas to spare. It covers EOA and storage-writing recipients, and a
recipient that owns the vault, refunds one wei, and catches a nested sweep revert. Claim tests cover
the first claim, another bit in an existing word, and the first bit in a new word.

The separate reentrancy tests check the exact `ReentrancyGuardReentrantCall` error. The callback has
ownership acquired through the real two-step API and puts ETH back before attempting reentry, so
neither an authorization error nor an empty balance can hide a missing guard. A bubbled rejection
must roll back the entire transfer; a later ordinary sweep must still work.

## Findings and limitations

No finding is open. The earlier low-severity timestamp finding (narrowing `block.timestamp` to `uint64`
before comparing it) is fixed: time checks now saturate. Its report was removed from this directory, and
`testFuzz_claimAcceptedOnlyInsideWindowForAnyTimestamp`, `test_claimStaysExpiredWhenTimestampWrapsUint64`
and `test_sweepStaysOpenWhenTimestampWrapsUint64` keep it covered.

The production leaves and proofs were not supplied, and the vault refuses empty proofs, so no test here
makes a successful claim against the production `MERKLE_ROOT`. Successful claims use
`TimeLockMerkleDropH20Harness`, which overrides only the root, with the public trees in the tests. On the
production root the tests cover rejection only. A production tree with a single leaf could never be claimed.

The brief does not bind a leaf to an index or a caller. One valid proof can therefore be used at any number
of unclaimed indices, by anyone who has seen it. The contract's README lists this as an open decision;
`test_documentedProperty_*` records it and does not claim that it is desirable.

`selfdestruct` is used only in the forced-ETH test fixture's constructor, in the same transaction that
creates it. Its compiler deprecation warning is expected; it does not add that opcode to the application.

The final local build/test results are recorded in `VALIDATION.md`.
