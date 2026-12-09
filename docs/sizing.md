# Sizing report

As an operator deciding whether to run a Lockness ledger provider, read this page to see how long each part takes to sync from genesis, how much disk and memory it holds at the chain tip, how storage grows with the chain points you retain, how large and how slow each answer with its proof is, and which configurations fit on one machine, on preprod and on mainnet. Every number can be rerun: the tables are generated from the raw results committed under `docs/results/` by committed recipes, and a number nobody has measured says so.

## Reading the tables

A cell is one of three things:

- a measured value with its unit and a footnote that gives the chain point it was measured at (slot and block hash) and the hardware it ran on;
- an estimate, which reads `estimate:` before the value, links the derivation of the estimate and carries the same footnote. An estimate states what it was computed from and the cited figure it rests on;
- `pending (<reason>)`: nothing has been measured, or a run has not reached the chain tip, and the reason says which.

A sync that has not reached the tip never shows a duration: its cell reads `pending (sync not at the tip)`. A sync that was started more than once shows no phase time and no readiness time, whatever its samples say: each reads `pending (sync restarted; phase times not measured)`. The scan time of an archive is published separately, after the scan of mainnet reaches the tip.

## Preprod

<!-- report:begin preprod -->
| Part | Initial sync | Disk at tip | Memory at tip | Rollback at maximum depth | Answer size | Proof size | Latency |
|---|---|---|---|---|---|---|---|
| Address tree | pending (sync restarted; phase times not measured) | pending (sync in progress at slot 64366521) | pending (sync in progress at slot 64366521) | pending (the rollback time needs the undo rate of the engine, which is not yet cited) | pending (the list of live outputs is produced by the archive scan, not yet recorded) | pending (the list of live outputs is produced by the archive scan, not yet recorded) | pending (the list of live outputs is produced by the archive scan, not yet recorded) |
| Asset tree | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) |
| Retained chain points | pending (see the section on retained chain points: its storage and read latency are given there by sampling interval) | pending (see the section on retained chain points: its storage and read latency are given there by sampling interval) | pending (see the section on retained chain points: its storage and read latency are given there by sampling interval) | pending (see the section on retained chain points: its storage and read latency are given there by sampling interval) | pending (see the section on retained chain points: its storage and read latency are given there by sampling interval) | pending (see the section on retained chain points: its storage and read latency are given there by sampling interval) | pending (see the section on retained chain points: its storage and read latency are given there by sampling interval) |
| Archive index | pending (initial-scan time published separately) | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) |
| Archive filtered copy | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) |
| Lineage indexes | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) | pending (the archive scan of preprod is not yet run and recorded) |

| Phase of the address-tree sync | Time |
|---|---|
| restore | pending (sync restarted; phase times not measured) |
| replay | pending (sync restarted; phase times not measured) |
| readiness | pending (sync restarted; phase times not measured) |
<!-- report:end preprod -->

### Retained chain points on preprod

Storage per retained day and the time to read a point some intervals back, against the sampling interval. An output created and spent inside one interval is not a change of that interval.

<!-- report:begin curve preprod -->
pending (see the section on retained chain points: its storage and read latency are given there by sampling interval)
<!-- report:end curve preprod -->

### Which configurations fit on one machine, on preprod

<!-- report:begin fits preprod -->
pending (no configuration is summed yet: the address tree, the archive and the curve of preprod are not all measured)
<!-- report:end fits preprod -->

### How each estimate on preprod is derived

<!-- report:begin derivations preprod -->
No result of this network carries an estimate.
<!-- report:end derivations preprod -->

## Mainnet

<!-- report:begin mainnet -->
| Part | Initial sync | Disk at tip | Memory at tip | Rollback at maximum depth | Answer size | Proof size | Latency |
|---|---|---|---|---|---|---|---|
| Address tree | pending (sync not at the tip) | pending (sync in progress at slot 3416274) | pending (sync in progress at slot 3416274) | pending (the rollback time needs the undo rate of the engine, which is not yet cited) | pending (the list of live outputs is produced by the archive scan, not yet recorded) | pending (the list of live outputs is produced by the archive scan, not yet recorded) | pending (the list of live outputs is produced by the archive scan, not yet recorded) |
| Asset tree | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) |
| Retained chain points | pending (see the section on retained chain points: its storage and read latency are given there by sampling interval) | pending (see the section on retained chain points: its storage and read latency are given there by sampling interval) | pending (see the section on retained chain points: its storage and read latency are given there by sampling interval) | pending (see the section on retained chain points: its storage and read latency are given there by sampling interval) | pending (see the section on retained chain points: its storage and read latency are given there by sampling interval) | pending (see the section on retained chain points: its storage and read latency are given there by sampling interval) | pending (see the section on retained chain points: its storage and read latency are given there by sampling interval) |
| Archive index | pending (initial-scan time published separately) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) |
| Archive filtered copy | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) |
| Lineage indexes | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) |
<!-- report:end mainnet -->

### Retained chain points on mainnet

<!-- report:begin curve mainnet -->
pending (see the section on retained chain points: its storage and read latency are given there by sampling interval)
<!-- report:end curve mainnet -->

### Which configurations fit on one machine, on mainnet

<!-- report:begin fits mainnet -->
pending (no configuration is summed yet: the address tree, the archive and the curve of mainnet are not all measured)
<!-- report:end fits mainnet -->

### How each estimate on mainnet is derived

<!-- report:begin derivations mainnet -->
No result of this network carries an estimate.
<!-- report:end derivations mainnet -->

## What each part is

| Part | What it serves | How it is measured |
|---|---|---|
| Address tree | membership and completeness of an address, the UTxO set as cardano-utxo-csmt keeps it | the running service of cardano-utxo-csmt at revision f513705, syncing from genesis |
| Asset tree | absence and uniqueness of an asset, every asset of a policy | the cardano-utxo-csmt revision that adds it (lambdasistemi/cardano-utxo-csmt#242), once it exists |
| Retained chain points | sessions at a past chain point | storage and read latency against the sampling interval: every block, every 10 blocks, every hour, every epoch |
| Archive index | a transaction by its id, as an index over the node's own blocks | index size and the latency of fetching a transaction |
| Archive filtered copy | the same for one application's policies (the scanner has no address filter) | size against the index form |
| Lineage indexes | a whole lineage in one round trip, forward walks from a cached point | size and build rate |

## What each column measures

| Column | Definition | Recipe |
|---|---|---|
| Initial sync | elapsed time from the start of the run to the first sample at which the service reports it is ready, published only for a sync with exactly one recorded start of the service. The service may have been ready earlier, so the cell states by how much at most: the gap to the last sample before it that read not-ready, taken from the recorded samples. The duration and the gap are shown rounded up to the next tenth, never down | `just sync-summary <network>` |
| Disk at tip | size in bytes of the database directory once the service is ready | `just tip-footprint <network>` |
| Memory at tip | resident memory of the service process at its latest sample once it is ready | `just tip-footprint <network>` |
| Rollback at maximum depth | time to undo the blocks of the deepest rollback the chain allows (2160 blocks): the operations the last 2160 blocks need, over a cited undo rate, an estimate; the operations and their bytes are counted from the change stream | `just rollback-depth <network>` |
| Answer size | median size of the response to a query of outputs by address, over a sample of live outputs | `just request-sample <network> <n>` |
| Proof size | median size of the response that proves one output is in the set | `just request-sample <network> <n>` |
| Latency | median and 99th percentile of the time to answer the proof request | `just request-sample <network> <n>` |

A request sample draws its outputs at random, with a recorded seed, from a list of outputs live at a stated chain point. An output the service no longer holds is counted apart and left out of every size and every time. If the chain tip moved while the sample ran, the result records both points and no sizes.

## How the curve and the fits are computed

The retained-points curve and the rollback row are computed from the change stream of the archive scan (every output created and spent in the last ten epochs, block by block) and its block statistics. Both are copied once, the copy is hashed and kept, and only the blocks on which the stream and the statistics agree are used: the same block hash and the same number of outputs created and spent; a last block cut short by a scan still writing is cut back, and the result names the end point.

| Quantity | How it is obtained |
|---|---|
| Changed leaves per retained point | outputs created or spent inside one sampling interval; one created and spent inside the same interval is not counted for it |
| Leaf term of the storage per day | changed leaves over the days of the window, times the bytes per leaf: the database bytes of the address tree at the tip over the leaf count at the tip (outputs created minus spent, from the block statistics) |
| Interior term of the storage per day, an estimate | the same changed leaves times the depth of the tree (interior nodes per changed leaf) times the cited bytes of an interior node |
| Read latency d intervals back, an estimate | d times the changed leaves per retained point over the cited undo rate |
| Fits | the sum of the disk and of the memory of each part of a configuration, and of the storage of the retained points, against the measuring host and the named sizes; a part with no figure gives no total |

## Rerun every number

Everything below runs in the development shell (`nix develop`).

1. `just host-facts` records the processor, memory and disks of the machine in `docs/results/host.json`. Every result refers to that record.
2. `just sync-start <network> <port> <image>` starts a sync from genesis. The launch command it prints with `DRY_RUN=1` equals the one recorded for each running sync in `docs/results/<network>/address-tree-run.env`.
3. `just sync-summary <network>`, `just tip-footprint <network>` and `just request-sample <network> <n>` write their results under `docs/results/<network>/`.
4. `ARCHIVE_DIR=<directory> just archive-sizes <network>`, `just archive-fetch-sample <network> <n>` and `just lineage-sample <network> <policy>` write the results of the archive and of the lineage indexes, read from the archive directory named by `ARCHIVE_DIR` (default `archive`).
5. `just retained-curve <network>`, `just rollback-depth <network>` and `just fits <network> <sizes file>` write the curve, the rollback row and the configurations.
6. `just report` regenerates the tables above from `docs/results/`. Continuous integration fails when this page differs from what the recipe generates, and the recipe refuses a result that lacks its chain point or its hardware, an estimate without its derivation, and a rollback time that is not labelled an estimate.

Existing measurements of cardano-utxo-csmt are reused where they exist and cited by commit.
