# Local validation

Both required checks completed successfully with offline execution and generated artifacts confined to scratch:

```sh
forge build --offline --out test/scratch/out --cache-path test/scratch/cache
FOUNDRY_FUZZ_SEED=0x52e50cd73914ac772d48b09d6c828f358cd6b88679600f78ba1453ba021fa12e forge test --offline --out test/scratch/out --cache-path test/scratch/cache
```

Build exit status: **0**. Test exit status: **0**. Actual final test summary:

```text
Ran 5 test suites in 28.07s (30.65s CPU time): 79 tests passed, 0 failed, 0 skipped (79 total tests)
TimeLockMerkleDropH20InvariantTest invariants (runs: 256, calls: 32768, reverts: 0)
```

This Forge runner reports the four invariant functions together as one campaign; all four are listed
as passing. The original 51 tests, 20 new adversarial tests, six wallet-gas tests, the deterministic
handler exercise, and the invariant campaign all passed. Each of the six new stateless fuzz tests
ran 1,000 cases. The campaign performed 32,768 calls with zero handler reverts or discards.

The scoped formatting check passed for all authored Solidity files. The supplied WalletGas helper
matches the reference exactly. Existing tracked application, deployment, dependency, and configuration
files have no diff. All added executable tests and helpers are within `test/`; the root finding report
is the exception explicitly requested by the assignment and is also preserved as `test/findings.json`.

The build retains application lint warnings and the expected SELFDESTRUCT deprecation warning for
the test-only forced-ETH constructor. No configuration was changed to suppress checks.

The timestamp-wrap proof was run separately before removing its active scratch test file:
**two expected failures**, one reopening an expired claim and one relocking a sweep. Its full source,
concrete inputs, expected-versus-actual outcomes, and reproduction command are in `findings.json`.
The report and embedded proof were read back and checked for consistency. The passing suite never
asserts that the defective wrapped-timestamp behavior is correct.

The production Merkle leaf/proof dataset was unavailable. The test strategy and this limitation are
explained in `README.md`. No private-tree data, deployment results, or chain observations were fabricated.
No on-chain deployment or external protected launch rehearsal was performed by this test contribution.
