# TimeLockMerkleDropH20 test coverage

This contribution extends the accepted tests without changing the application, deployment script,
dependencies, or Foundry configuration. New tests deploy the production `TimeLockMerkleDropH20`
directly. The existing known-tree tests continue to use their explicitly identified root-only harness.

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
| `handlers/TimeLockMerkleDropH20Handler.sol` | Three claimant/donor actors; two accepting recipients and a rejecting recipient; ordinary and forced deposits; claims; monotonic time; owner and unauthorized sweeps; ownership nomination, acceptance, and renunciation. |
| `TimeLockMerkleDropH20WalletGas.t.sol` | Supplied wallet-gas helper applied to three sweep scenarios and three claim storage states. |
| `utils/WalletGas.sol` | Complete helper copied from the supplied Foundry reference. |
| `utils/SweepActors.sol` | Storage-writing/rejecting recipient, refunding reentrant owner, and constructor-only forced-ETH fixture. These are test contracts, not deployed applications. |

## Properties and their basis

The supplied Pashov discovery guides were applied locally, using the Trail of Bits guidance to avoid
vacuous tests and generate meaningful valid and invalid inputs. The following is the resulting
coverage map; no separate agents or external analysis service were used.

| Discovery pass | Property | Basis and test location |
| --- | --- | --- |
| Conservation | Vault ETH plus cumulative sweeps equals cumulative deposits; each recipient receives exactly the modeled payment; `claimCount` equals distinct successful indices. | Exact accounting identities over `receive()` (source line 120), `claim()` (134), and `sweepAfterExpiry()` (158). Checked by the ETH and claim-record invariants. |
| Round trips and narrowing | Repeated deposit/sweep cycles transfer every wei, including one wei and forced ETH; constructor deployment accepts full-width timestamps. Narrowing time before comparison must not alter expiry semantics. | Zero-fee whole-balance sweep in the brief, source lines 159–167; time cast at lines 135 and 159. Amount and constructor fuzz tests pass; the timestamp-wrap mismatch is reported separately. There are no shares, prices, or rounding conversions to invent tests for. |
| State transitions | Claim flags never clear; records keep the first claimant/time; failed calls do not consume indices; count equals the independent record model; expiry precedes duplicate/proof checks. | Brief's claim order and one claim per index, source lines 135–148 and 190–200. Unit, fuzz, and record/model invariants. |
| Adversarial flows | Unauthorized/pending owners cannot sweep; refused transfers preserve funds and permit a later retry; a reentrant owner cannot sweep a refunded wei; the guard resets after success or revert. | Owner-only guarded sweep, source lines 158–167. Exact revert data, callback state, balances, and recovery are asserted. |
| Protocol type | The claim vault remains a non-token with zero supply and fixed metadata; no funds leave before expiry; the window does not reopen as modeled time advances. | Brief's non-token, fixed-window guarantees; source lines 174–186. Metadata/window and ETH invariants, plus nonpayable/zero-payout tests. |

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
30 days after expiry, with explicit boundary choices. Ownership renunciation is included; its
documented loss of sweep permission is modeled, not mistaken for a promise of sweep liveness.

## Wallet gas and reentrancy

The supplied helper snapshots state and compares return data and all recorded events at the smallest
successful gas allowance versus gas to spare. It covers EOA and storage-writing recipients, and a
recipient that owns the vault, refunds one wei, and catches a nested sweep revert. Claim tests cover
the first claim, another bit in an existing word, and the first bit in a new word.

The separate reentrancy tests check the exact `ReentrancyGuardReentrantCall` error. The callback has
ownership acquired through the real two-step API and puts ETH back before attempting reentry, so
neither an authorization error nor an empty balance can hide a missing guard. A bubbled rejection
must roll back the entire transfer; a later ordinary sweep must still work.

## Finding and limitations

`.imd-findings.json` contains one low-severity timestamp-range finding with the complete self-contained
Foundry proof. `findings.json` in this test directory preserves the same report within the submitted
test paths. The root report is explicitly requested by the assignment; the application remains unchanged.
The proof was run from `test/scratch/TimestampWidthProof.t.sol` and both tests failed as expected:

- At `(uint256(1) << 64) + 1798722000`, `isWindowOpen()` is false but a valid claim succeeds instead of
  reverting `DropExpired`.
- At `uint256(1) << 64`, an owner sweep of a funded vault reverts `NotYetExpired(1798808400, 0)`.

Both follow from converting `block.timestamp` to `uint64` before comparing it. These are extremely
remote timestamps, not a practical present-day Sepolia exploit. The passing suite does not assert
that the wrapped behavior is correct. The failing file is embedded in the JSON report, not included
as an active test in the submitted suite. To reproduce it, save the report's `proof` string as a
scratch `.t.sol` file and run `forge test --match-path` on that file. Remove it afterward when running
the passing regression suite.

The production Merkle leaf/proof dataset was not supplied. Production success tests use the exact
specified OpenZeppelin identity `verify([], MERKLE_ROOT, MERKLE_ROOT) == true`; they do not claim to
authenticate a real recipient or prove off-chain index/leaf binding. Existing multi-level proof tests
use the known-tree harness. No private-tree data, deployment results, or chain observations were
fabricated. This is a local test contribution, not a Sepolia deployment.

`selfdestruct` is used only in the forced-ETH test fixture's constructor, in the same transaction that
creates it. Its compiler deprecation warning is expected; it does not add that opcode to the application.

The final local build/test results are recorded in `VALIDATION.md`.
