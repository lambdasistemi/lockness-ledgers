# Sizing report

As an operator deciding whether to run a Lockness ledger provider, read this page to see how long each part takes to sync from genesis, how much disk and memory it holds at the chain tip, how large and how slow each answer with its proof is, on preprod and on mainnet. Every number can be rerun: the tables are generated from the raw results committed under `docs/results/` by a committed recipe, and a number nobody has measured says so.

## Reading the tables

A cell is one of three things:

- a measured value with its unit and a footnote that gives the chain point it was measured at (slot and block hash) and the hardware it ran on;
- `pending (<reason>)`: nothing has been measured, or a run has not reached the chain tip, and the reason says which;
- an estimate, which states its derivation next to the value. No estimate appears yet.

A sync that has not reached the tip is never shown as a duration: its cell reads `pending (sync in progress at slot <n>)` with the slot its latest sample reached.

## Preprod

<!-- report:begin preprod -->
| Part | Initial sync | Disk at tip | Memory at tip | Rollback at maximum depth | Answer size | Proof size | Latency |
|---|---|---|---|---|---|---|---|
| Address tree | pending (sync in progress at slot 63710796) | pending (sync in progress at slot 64366521) | pending (sync in progress at slot 64366521) | pending (rollback at maximum depth is measured together with the retained chain points, in a later change) | pending (the list of live outputs is produced by the archive scan, not yet recorded) | pending (the list of live outputs is produced by the archive scan, not yet recorded) | pending (the list of live outputs is produced by the archive scan, not yet recorded) |
| Asset tree | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) |
| Retained chain points | pending (storage and read latency against the sampling interval are measured in a later change, from the per-block change stream) | pending (storage and read latency against the sampling interval are measured in a later change, from the per-block change stream) | pending (storage and read latency against the sampling interval are measured in a later change, from the per-block change stream) | pending (storage and read latency against the sampling interval are measured in a later change, from the per-block change stream) | pending (storage and read latency against the sampling interval are measured in a later change, from the per-block change stream) | pending (storage and read latency against the sampling interval are measured in a later change, from the per-block change stream) | pending (storage and read latency against the sampling interval are measured in a later change, from the per-block change stream) |
| Archive index | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) |
| Archive filtered copy | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) |
| Lineage indexes | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) |
<!-- report:end preprod -->

## Mainnet

<!-- report:begin mainnet -->
| Part | Initial sync | Disk at tip | Memory at tip | Rollback at maximum depth | Answer size | Proof size | Latency |
|---|---|---|---|---|---|---|---|
| Address tree | pending (sync in progress at slot 3365513) | pending (sync in progress at slot 3416274) | pending (sync in progress at slot 3416274) | pending (rollback at maximum depth is measured together with the retained chain points, in a later change) | pending (the list of live outputs is produced by the archive scan, not yet recorded) | pending (the list of live outputs is produced by the archive scan, not yet recorded) | pending (the list of live outputs is produced by the archive scan, not yet recorded) |
| Asset tree | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) |
| Retained chain points | pending (storage and read latency against the sampling interval are measured in a later change, from the per-block change stream) | pending (storage and read latency against the sampling interval are measured in a later change, from the per-block change stream) | pending (storage and read latency against the sampling interval are measured in a later change, from the per-block change stream) | pending (storage and read latency against the sampling interval are measured in a later change, from the per-block change stream) | pending (storage and read latency against the sampling interval are measured in a later change, from the per-block change stream) | pending (storage and read latency against the sampling interval are measured in a later change, from the per-block change stream) | pending (storage and read latency against the sampling interval are measured in a later change, from the per-block change stream) |
| Archive index | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) |
| Archive filtered copy | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) |
| Lineage indexes | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) |
<!-- report:end mainnet -->

## What each part is

| Part | What it serves | How it is measured |
|---|---|---|
| Address tree | membership and completeness of an address, the UTxO set as cardano-utxo-csmt keeps it | the running service of cardano-utxo-csmt at revision f513705, syncing from genesis |
| Asset tree | absence and uniqueness of an asset, every asset of a policy | the cardano-utxo-csmt revision that adds it, once it exists |
| Retained chain points | sessions at a past chain point | storage and read latency against the sampling interval: every block, every 10 blocks, every hour, every epoch boundary |
| Archive index | a transaction by its id, as an index over the node's own blocks | index size and the latency of fetching a transaction |
| Archive filtered copy | the same for one application's policies (the scanner has no address filter) | size against the index form |
| Lineage indexes | a whole lineage in one round trip, forward walks from a cached point | size and build rate |

## What each column measures

| Column | Definition | Recipe |
|---|---|---|
| Initial sync | elapsed time from the start of the run to the first sample at which the service reports it is ready. The service may have been ready earlier, so the cell states by how much at most: the gap to the last sample before it that read not-ready, taken from the recorded samples. The duration and the gap are shown rounded up to the next tenth, never down | `just sync-summary <network>` |
| Disk at tip | size in bytes of the database directory once the service is ready | `just tip-footprint <network>` |
| Memory at tip | resident memory of the service process at its latest sample once it is ready | `just tip-footprint <network>` |
| Rollback at maximum depth | storage and time to undo the blocks of the deepest rollback the chain allows | measured in a later change |
| Answer size | median size of the response to a query of outputs by address, over a sample of live outputs | `just request-sample <network> <n>` |
| Proof size | median size of the response that proves one output is in the set | `just request-sample <network> <n>` |
| Latency | median and 99th percentile of the time to answer the proof request | `just request-sample <network> <n>` |

A request sample draws its outputs at random, with a recorded seed, from a list of outputs live at a stated chain point. An output the service no longer holds is counted apart and left out of every size and every time. If the chain tip moved while the sample ran, the result records both points and no sizes.

## Rerun every number

Everything below runs in the development shell (`nix develop`).

1. `just host-facts` records the processor, memory and disks of the machine in `docs/results/host.json`. Every result refers to that record.
2. `just sync-start <network> <port> <image>` starts a sync from genesis. The launch command it prints with `DRY_RUN=1` equals the one recorded for each running sync in `docs/results/<network>/address-tree-run.env`.
3. `just sync-summary <network>`, `just tip-footprint <network>` and `just request-sample <network> <n>` write their results under `docs/results/<network>/`.
4. `just report` regenerates the tables above from `docs/results/`. Continuous integration fails when this page differs from what the recipe generates, and the recipe refuses a result that lacks its chain point or its hardware.

Existing measurements of cardano-utxo-csmt are reused where they exist and cited by commit.
