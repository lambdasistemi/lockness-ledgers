# Sizing of the version-one ledger provider

Issue: https://github.com/lambdasistemi/lockness-services/issues/1

## User story

As an operator deciding whether to run a Lockness ledger provider, I read the sizing report and see, for preprod
and mainnet, how long the initial sync takes, how much disk and memory the provider holds at the tip, how storage
grows with the number of chain points I retain, what the transaction archive costs in each form, and how large
and slow each answer with its proof is. I can rerun every number myself.

## Design references

- lambdasistemi/lockness#43, section "Version one": the scope measured here.
- lambdasistemi/lockness#41: lineage walks and the client's frontier of verified transactions.
- lambdasistemi/lockness#44: questions about "ever"; excluded.

## Acceptance criteria

- The report `docs/sizing.md` holds one table for preprod and one for mainnet, one row per part: address tree,
  asset tree, retained chain points, archive as an index over the node's blocks, archive as a filtered copy,
  lineage indexes. Columns: initial sync, disk at the tip, memory at the tip, rollback at maximum depth,
  per-request answer size, proof size and latency.
- Every cell states its unit, its chain point and the hardware it was measured on, or is marked
  `pending (<reason>)`, or `estimate: <derivation>` with the derivation linked.
- The retained-points curve gives storage and read latency against the sampling interval: every block, every
  10 blocks, every hour, every epoch boundary.
- Every number is produced by a committed `just` recipe from raw results committed under `docs/results/`; the
  report tables are generated from those results, and CI fails when they differ.
- Existing cardano-utxo-csmt measurements are reused where they exist and cited by commit.
- The report states which configurations fit on one machine of named size.

## Limits

- Measurements read the node and any running service; they never stop, restart or reconfigure them.
- The asset tree is measured with the cardano-utxo-csmt revision that adds it
  (lambdasistemi/cardano-utxo-csmt#242); until then its row is pending.
- Engine capabilities missing for a measurement are requested in cardano-utxo-csmt, not built here.
