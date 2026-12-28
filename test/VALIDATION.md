# Local validation

Second round, after the vault was changed to refuse empty proofs, disable `renounceOwnership`, refuse a
sweep to itself, and saturate its timestamp. Run with forge 1.9.0 and solc 0.8.26:

```sh
forge build
FOUNDRY_FUZZ_SEED=0x52e50cd73914ac772d48b09d6c828f358cd6b88679600f78ba1453ba021fa12e forge test
```

Both commands exit 0: 91 tests pass, 0 fail, 0 are skipped. Forge counts the four invariants as one test.
The campaign makes 256 runs of 128 calls (32,768 calls) with no handler revert.

The adversarial, invariant and wallet-gas suites were also run against twelve copies of the contract, each
with one deliberate defect, using 32 invariant runs instead of 256. An unmodified copy passed. Each of
these was detected by at least one test:

- accept an empty proof; skip the duplicate check; clear the other bits of a bitmap word
- open one second early; still accept claims at `EXPIRES_AT`; refuse a sweep at `EXPIRES_AT`
- remove `nonReentrant` or `onlyOwner` from the sweep; allow a sweep to the vault; ignore a failed transfer
- let `renounceOwnership` succeed without reverting; truncate the timestamp to 64 bits

No on-chain deployment or protected launch rehearsal was performed. See `README.md` for what the missing
production leaves leave untested.
