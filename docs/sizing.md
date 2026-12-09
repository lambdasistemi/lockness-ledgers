# Sizing report

As an operator deciding whether to run a Lockness ledger provider, read this page to see how long each part takes to sync from genesis, how much disk and memory it holds at the chain tip, how storage grows with the chain points you retain, how large and how slow each answer with its proof is, and which configurations fit on one machine, on preprod and on mainnet. Every number can be rerun: the tables are generated from the raw results committed under `docs/results/` by committed recipes, and a number nobody has measured says so.

## Reading the tables

A cell is one of three things:

- a measured value with its unit and a footnote that gives the chain point it was measured at (slot and block hash) and the hardware it ran on;
- an estimate, which reads `estimate:` before the value, links the derivation of the estimate and carries the same footnote. An estimate states what it was computed from and the cited figure it rests on;
- `pending (<reason>)`: nothing has been measured, or a run has not reached the chain tip, and the reason says which.

A sync that has not reached the tip never shows a duration: its cell reads `pending (sync not at the tip)`. A sync that was started more than once shows no phase time and no readiness time, whatever its samples say: each reads `pending (sync restarted; phase times not measured)`. The scan time of an archive is published by its own recipe, only when the record shows that one process ran the whole scan; until then its cell reads pending.

## Preprod

<!-- report:begin preprod -->
| Part | Initial sync | Disk at tip | Memory at tip | Rollback at maximum depth | Answer size | Proof size | Latency |
|---|---|---|---|---|---|---|---|
| Address tree | pending (sync restarted; phase times not measured) | 2.2 GiB [^preprod-address-tree-tip] | 902.0 MiB [^preprod-address-tree-tip] | pending (rollback cost at depth 2160 not measured; cardano-utxo-csmt #251, #252) | 1.1 KiB [^preprod-address-tree-requests] | 5.6 KiB [^preprod-address-tree-requests] | p50 2.8 ms, p99 4.3 ms [^preprod-address-tree-requests] |
| Asset tree | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (rollback cost at depth 2160 not measured; cardano-utxo-csmt #251, #252) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) |
| Retained chain points | pending (retained-points curve: agreement between the change stream and the block statistics not established; cardano-utxo-csmt #251, #252) | pending (retained-points curve: agreement between the change stream and the block statistics not established; cardano-utxo-csmt #251, #252) | pending (retained-points curve: agreement between the change stream and the block statistics not established; cardano-utxo-csmt #251, #252) | pending (rollback cost at depth 2160 not measured; cardano-utxo-csmt #251, #252) | pending (retained-points curve: agreement between the change stream and the block statistics not established; cardano-utxo-csmt #251, #252) | pending (retained-points curve: agreement between the change stream and the block statistics not established; cardano-utxo-csmt #251, #252) | pending (retained-points curve: agreement between the change stream and the block statistics not established; cardano-utxo-csmt #251, #252) |
| Archive index | 4.2 h [^preprod-archive-index-sync] | 1.1 GiB [^preprod-archive-index-tip] | pending (the memory of the archive queries is not measured) | pending (rollback cost at depth 2160 not measured; cardano-utxo-csmt #251, #252) | 702 B [^preprod-archive-index-requests] | pending (the archive answers without a proof) | p50 34.4 ms, p99 110.1 ms [^preprod-archive-index-requests] |
| Archive filtered copy | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | 44.6 KiB [^preprod-archive-copy-tip] | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (rollback cost at depth 2160 not measured; cardano-utxo-csmt #251, #252) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) |
| Lineage indexes | pending (the lineage indexes are built by the same scan as the archive index; their time is not published apart from it) | 3.5 GiB [^preprod-lineage-indexes-tip] | pending (the memory of the archive queries is not measured) | pending (rollback cost at depth 2160 not measured; cardano-utxo-csmt #251, #252) | 227 B [^preprod-lineage-indexes-requests] | pending (the lineage indexes answer without a proof) | p50 2.3 ms, p99 2.5 ms [^preprod-lineage-indexes-requests] |

| Phase of the address-tree sync | Time |
|---|---|
| restore | pending (sync restarted; phase times not measured) |
| replay | pending (sync restarted; phase times not measured) |
| readiness | pending (sync restarted; phase times not measured) |

[^preprod-address-tree-requests]: slot 141119075, block d09e1329bac92bd3efa847eb9b089f71a3da3c46152d0c1da7da5cf1447b9933, hardware sizing-host (AMD EPYC 7502P 32-Core Processor, 64 logical CPUs, 251.5 GiB RAM, nvme SAMSUNG MZQL23T8HCLS-00A07)

[^preprod-address-tree-tip]: slot 141111625, block 625bc627003cb34208709ae5124e1b3af424004906d13c84ad601375fe53469c, hardware sizing-host (AMD EPYC 7502P 32-Core Processor, 64 logical CPUs, 251.5 GiB RAM, nvme SAMSUNG MZQL23T8HCLS-00A07)

[^preprod-archive-copy-tip]: slot 141115485, block 6edeb4ad3a88a773af1a49ae1b4ef722e1d8737e265a2ad80da32c7ed53212d2, hardware sizing-host (AMD EPYC 7502P 32-Core Processor, 64 logical CPUs, 251.5 GiB RAM, nvme SAMSUNG MZQL23T8HCLS-00A07)

[^preprod-archive-index-requests]: slot 141115485, block 6edeb4ad3a88a773af1a49ae1b4ef722e1d8737e265a2ad80da32c7ed53212d2, hardware sizing-host (AMD EPYC 7502P 32-Core Processor, 64 logical CPUs, 251.5 GiB RAM, nvme SAMSUNG MZQL23T8HCLS-00A07)

[^preprod-archive-index-sync]: slot 141115485, block 6edeb4ad3a88a773af1a49ae1b4ef722e1d8737e265a2ad80da32c7ed53212d2, hardware sizing-host (AMD EPYC 7502P 32-Core Processor, 64 logical CPUs, 251.5 GiB RAM, nvme SAMSUNG MZQL23T8HCLS-00A07)

[^preprod-archive-index-tip]: slot 141115485, block 6edeb4ad3a88a773af1a49ae1b4ef722e1d8737e265a2ad80da32c7ed53212d2, hardware sizing-host (AMD EPYC 7502P 32-Core Processor, 64 logical CPUs, 251.5 GiB RAM, nvme SAMSUNG MZQL23T8HCLS-00A07)

[^preprod-lineage-indexes-requests]: slot 141115485, block 6edeb4ad3a88a773af1a49ae1b4ef722e1d8737e265a2ad80da32c7ed53212d2, hardware sizing-host (AMD EPYC 7502P 32-Core Processor, 64 logical CPUs, 251.5 GiB RAM, nvme SAMSUNG MZQL23T8HCLS-00A07)

[^preprod-lineage-indexes-tip]: slot 141115485, block 6edeb4ad3a88a773af1a49ae1b4ef722e1d8737e265a2ad80da32c7ed53212d2, hardware sizing-host (AMD EPYC 7502P 32-Core Processor, 64 logical CPUs, 251.5 GiB RAM, nvme SAMSUNG MZQL23T8HCLS-00A07)
<!-- report:end preprod -->

### Retained chain points on preprod

Storage per retained day and the time to read a point some intervals back, against the sampling interval (every block, every 10 blocks, every hour, every epoch). The curve is not measured yet: it needs the change stream of the archive scan and the block statistics to agree block by block, which is not established, and the undo rate of the engine, which cardano-utxo-csmt measures in #251 and #252.

<!-- report:begin curve preprod -->
pending (retained-points curve: agreement between the change stream and the block statistics not established; cardano-utxo-csmt #251, #252)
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
| Address tree | pending (sync not at the tip) | pending (sync in progress at slot 3416274) | pending (sync in progress at slot 3416274) | pending (rollback cost at depth 2160 not measured; cardano-utxo-csmt #251, #252) | pending (the list of live outputs is produced by the archive scan, not yet recorded) | pending (the list of live outputs is produced by the archive scan, not yet recorded) | pending (the list of live outputs is produced by the archive scan, not yet recorded) |
| Asset tree | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (rollback cost at depth 2160 not measured; cardano-utxo-csmt #251, #252) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) | pending (the asset tree needs the cardano-utxo-csmt revision of lambdasistemi/cardano-utxo-csmt#242, not yet measured) |
| Retained chain points | pending (retained-points curve: agreement between the change stream and the block statistics not established; cardano-utxo-csmt #251, #252) | pending (retained-points curve: agreement between the change stream and the block statistics not established; cardano-utxo-csmt #251, #252) | pending (retained-points curve: agreement between the change stream and the block statistics not established; cardano-utxo-csmt #251, #252) | pending (rollback cost at depth 2160 not measured; cardano-utxo-csmt #251, #252) | pending (retained-points curve: agreement between the change stream and the block statistics not established; cardano-utxo-csmt #251, #252) | pending (retained-points curve: agreement between the change stream and the block statistics not established; cardano-utxo-csmt #251, #252) | pending (retained-points curve: agreement between the change stream and the block statistics not established; cardano-utxo-csmt #251, #252) |
| Archive index | pending (initial-scan time published separately) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (rollback cost at depth 2160 not measured; cardano-utxo-csmt #251, #252) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) |
| Archive filtered copy | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (rollback cost at depth 2160 not measured; cardano-utxo-csmt #251, #252) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) | pending (address filters removed: start-point coverage not guaranteed; the copy by policy is not yet recorded) |
| Lineage indexes | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (rollback cost at depth 2160 not measured; cardano-utxo-csmt #251, #252) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) | pending (the archive scan of mainnet is not yet run and recorded) |
<!-- report:end mainnet -->

### Retained chain points on mainnet

<!-- report:begin curve mainnet -->
pending (retained-points curve: agreement between the change stream and the block statistics not established; cardano-utxo-csmt #251, #252)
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
| Disk at tip | size in bytes of the database directory once the service is ready. For the archive index, the filtered copy and the lineage indexes it is the bytes of the keys and values of the columns of the part before the database compresses them, as the scanner counts them; the size of the whole archive directory on disk is in the result of each part and is what the fits sum. The archive database cannot be opened without changing its files, so these figures are read from a copy, and the size on disk is read from the original before the copy | `just tip-footprint <network>`, `just archive-sizes <network>` |
| Memory at tip | resident memory of the service process at its latest sample once it is ready | `just tip-footprint <network>` |
| Rollback at maximum depth | storage and time to undo the blocks of the deepest rollback the chain allows (2160 blocks); not measured yet: cardano-utxo-csmt #251 and #252 measure the cost | none yet |
| Answer size | median size of the response to a query of outputs by address, over a sample of live outputs | `just request-sample <network> <n> [<list of outputs>]` |
| Proof size | median size of the response that proves one output is in the set | `just request-sample <network> <n> [<list of outputs>]` |
| Latency | median and 99th percentile of the time to answer the proof request | `just request-sample <network> <n> [<list of outputs>]` |

A request sample draws its outputs at random, with a recorded seed, from a list of outputs live at a stated chain point. An output the service no longer holds is counted apart and left out of every size and every time. If the chain tip moved while the sample ran, the result records both points and no sizes. The preprod figures are over outputs drawn from the outputs the archive scan left unspent in the last ten epochs: the result names that list by its path, its number of lines and its sha256, and keeps the lines drawn beside it. The service follows a tip that keeps moving, so a sample that takes long sees it move and publishes no figure; the number of outputs asked, how many were answered and the largest answer are in the result file, `docs/results/preprod/address-tree-requests.json`, and the table shows the median answer and proof sizes and the median and 99th percentile of the proof time, over what was answered. With few outputs the 99th percentile is the largest of them.

The archive index and the lineage indexes fill the answer and latency columns from their own samples, not from the address tree's. Archive index: the answer is the median size of a transaction fetched by identifier and the latency is the median and the 99th percentile of the total time of a fetch, which includes the connection to the node (`just archive-fetch-sample <network> <n>`). Lineage indexes: the answer is the median size of the live output read back for an asset and the latency the median and the 99th percentile of the readback time, both over the readbacks that succeeded, by nearest rank (`just lineage-sample <network> <policy>`). For each asset of the policy the recipe selects one transaction, walks back from it to the mint and reads the selected output back; the page claims only what the raw rows record, which transactions were walked, read back and replayed, and an asset for which no output was found is a row of its own. It does not claim that the selection covers every live output of every asset. The number of readbacks is in the result file, and with few readbacks the percentiles are the smallest and the largest of them. Neither answers with a proof, and the proof cell says so.

## How the fits are computed

A configuration is a set of parts. Its disk is the sum of what each part occupies on disk (the size of its database directory as `du` reports it, never the logical bytes of its columns), and its memory is the sum of the resident memory of each part. A part with no figure gives no total: the cell reads `not established`, names the part, and the verdict against a machine is the same. The archive index, the filtered copy and the lineage indexes are one database and are sized together as the archive database. Each figure names its source in the result.

## Rerun every number

Everything below runs in the development shell (`nix develop`).

1. `just host-facts` records the processor, memory and disks of the machine in `docs/results/host.json`. Every result refers to that record.
2. `just sync-start <network> <port> <image>` starts a sync from genesis. The launch command it prints with `DRY_RUN=1` equals the one recorded for each running sync in `docs/results/<network>/address-tree-run.env`.
3. `just sync-summary <network>`, `just tip-footprint <network>` and `just request-sample <network> <n>` write their results under `docs/results/<network>/`.
4. `ARCHIVE_DIR=<directory> just archive-duration <network>`, `ARCHIVE_DIR=<directory> just archive-sizes <network>`, `just archive-fetch-sample <network> <n>` and `just lineage-sample <network> <policy>` write the results of the archive and of the lineage indexes, read from the archive directory named by `ARCHIVE_DIR` (default `archive`).
5. `just fits <network> <sizes file>` writes the configurations.
6. `just report` regenerates the tables above from `docs/results/`. Continuous integration fails when this page differs from what the recipe generates, and the recipe refuses a result that lacks its chain point or its hardware, an estimate without its derivation, and a rollback time that is not labelled an estimate; a value missing from a result shows its pending reason.

Existing measurements of cardano-utxo-csmt are reused where they exist and cited by commit.
