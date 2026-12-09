# Archive and lineage scanner

As an operator, I want to know what a transaction archive and a lineage index cost on preprod and on mainnet, before the provider promises them. The scanner builds both from the node's own chain, so that the sizing report can state their size, their build rate and the time of a fetch from measurements, each with the chain point and the machine it was measured on.

## What it does

One executable, `archive-scan`, follows a network over the node-to-client chain-sync protocol, through the node's local socket and nothing else, and builds one RocksDB database. Its queries read that database and fetch blocks from the node.

```text
  node (socket) ──chain sync──▶ extract ──▶ columns (one transaction per block)
                                   │               │
                                   │               └─▶ engine rollback log (the inverse of each block)
                                   └─▶ change stream + block statistics (files)

  fetch by id:   tx index ─▶ block row ─▶ node (intersect at the block before, take the next) ─▶ transaction
  lineage walk:  live output ─▶ fetch ─▶ the input that carries the asset ─▶ … ─▶ the mint
```

## What it keeps

| Column | Key | Value |
|---|---|---|
| `tx_index` | transaction id | slot, block hash, position in the block, validity flag |
| `blocks` | slot | block hash, the block before it, transaction count, the sizes of the two side files after it |
| `spent_by` | output reference | the id of the transaction that spends it (its collateral inputs when invalid) |
| `asset_txs` | policy, asset name, slot, transaction id | nothing |
| `filtered` | transaction id | the transaction as the block carries it, with its validity flag |
| `live` | output reference | not filled: address filters are removed from the scanner (see below) |
| `rollback` | slot | the inverse of the block, kept by the chain-following engine for the last 2161 blocks |

A transaction whose scripts failed validation consumes its collateral inputs and creates only its collateral return output; its ordinary inputs, outputs and mint field never took effect and are not recorded as moves.

Beside the database the scan appends one line to `invocations.tsv` each time it starts over the directory, once the start is allowed, and reports their number as `invocations` in `scan-summary.json`. The counts and the time of a summary cover the last invocation only. `archive-duration` reads this record (see below); the other recipes do not.

Beside the database the scan writes `change-stream.tsv` (a header line per block of the trailing window and a line for every output created and consumed, with its size and address), `block-stats.tsv` (one line per block), `scan-summary.json` and, at its end, `outputs-sample.txt` (`<transaction id>#<index> <address>` for the outputs created in the window and still unspent, which the address-tree request sample draws from). All hexadecimal.

## Run it

```text
just archive-scan <network> [<slot> <block hash>]      # POLICY and WINDOW_START_SLOT stated on the first launch
just archive-duration <network>                           # the initial-scan time, when one process is seen to have run all of it
just archive-sizes <network>
just archive-fetch-sample <network> <n>
just lineage-sample <network> <policy>
```

Each recipe takes the executable from `ARCHIVE_SCAN` (default `nix run .#archive-scan --`), keeps its data under `/srv/prod-hot/lockness-sizing/<network>/archive/` and writes its result under `docs/results/<network>/` with the chain point, the hardware reference and the raw observations it summarises. A refusal publishes nothing to `docs/results`; the files the scanner itself wrote stay in its data directory. The recipes refuse an unknown network, a failed scanner, a scan that did not reach the tip and a data volume below 30 GiB free.

A rerun of `archive-scan` resumes from the newest committed block. `archive-scan` publishes no initial-scan time: a scan may have been stopped and resumed, and the summary covers its last invocation only. Its cell reads `pending (initial-scan time published separately)` until `archive-duration` replaces the result; running `archive-scan` again writes the pending result back. The chain point of the last block, the sizes and the per-request figures are published as usual. The first launch records its command line in `run.env`, and every later launch runs exactly that command: another policy or window is refused by the recipe. A database created by a build that writes a configuration record also refuses, in the scanner, a run that differs in start point, policies or window. A database written by an earlier build, such as the running mainnet scan, has no record, gets none written, and is resumed as it stands; there the recipe is what keeps the policy and the window as launched. The free space of the volume is read again after the scanner exits, and nothing is published when it is below the floor.

## The initial-scan time

`just archive-duration <network>` publishes how long the first scan took, and only when the files of the archive directory show that one process ran all of it:

- `scan-summary.json` says the scan reached the tip in one invocation, with `started_utc` and `finished_utc` as UTC times, the second after the first, and a positive `seconds`;
- `invocations.tsv` holds one line and it says `fresh`;
- `run.env` names `scanner_pid` and `proc_start`;
- `continuity.tsv` (time, process number, start tick, alive, slot, one row about every minute) names that process in every row, in time order; the process is seen alive at least once; the first row is within 300 s after `started_utc` and not after `finished_utc`; no two rows are more than 300 s apart; no row shows it alive after one showed it gone; and a row shows it alive at or after `finished_utc`, so the process that wrote the summary is the one that was launched.

The duration is `finished_utc` minus `started_utc` from the summary, on the clock of the scanner. If any condition fails nothing is written and the recipe names the first one that failed. The result, `archive-index-sync.json`, carries the duration in seconds and hours, the chain point of the last block, and the four files, each copied beside it as `archive-<name>` with its sha256. The check on the continuity rows trusts the sampler that wrote them: it shows the rows agree with each other and with the summary, not that each row was truthful.

## Coverage and what the tests read

The tests read real blocks fetched from the preprod node (and, for Byron transactions, which preprod does not have, from the mainnet node) by `just fetch-fixtures`: every era from Byron to Conway, a transaction whose scripts failed, a collateral return, mint and burn fields, reference inputs, four consecutive blocks with many transactions and four blocks that hold the whole life of one registry thread token. `test/fixtures/blocks.tsv` records the network, the points and the sha256 of each. What a block says is read again from its bytes by a reader that does not use the ledger decoder (`test/Test/Independent.hs`); the extraction, the database and the files are compared with it.

| Truth | Where it is checked |
|---|---|
| every transaction of every block has exactly one index entry pointing at its block | `Test.ScanSpec`, index-complete-for-range |
| a fetched transaction hashes to its identifier; bytes are the block's | `Test.FetchSpec`, `Test.ExtractSpec` (also with a length written longer than needed, in Byron and Conway) |
| every spent-by entry names a transaction whose inputs (collateral when invalid) hold the key; reference inputs stay live | `Test.ScanSpec`, spent-by-consistent |
| the filtered copy holds the transactions whose outputs or valid mint field carry the policy, as the block carries them | `Test.ScanSpec`, filtered-copy-subset, against an independent replay |
| after a rollback no column, no file holds anything above the point; the state equals one that never saw the displaced blocks | `Test.ScanSpec`, `Test.StreamSpec` |
| a stop at any point, a torn write included, is repaired at the next start | `Test.ScanSpec`, restart cases |
| the change stream and the statistics agree with the blocks; the list of live outputs is the unspent outputs of the window | `Test.StreamSpec` |
| a walk reaches the mint, or stops with its reason; a replay is complete only when every fetch holds, the first transaction of every asset, in the order of the chain (slot, then position in the block), mints it with a valid transaction and a positive quantity, and every later one spends an output of an earlier one that carries the asset or mints more | `Test.LineageSpec` |

## What it refuses, and what it never does

- There is no address filter: the filtered copy selects by policy only. A copy selected by address cannot say that it saw every output at that address unless the scan started at the origin, so the report shows that copy as pending (address filters removed: start-point coverage not guaranteed).
- A block applied far from the tip, without a stored inverse, cannot be rolled back; an intersection below the rollback coverage stops the scan, naming the gap.
- The free space of the data volume is read before the start, after every commit and at the end; below the floor (30 GiB by default) the scan stops and publishes neither summary nor list.
- A database written before the side-file sizes were recorded can be read but not resumed.
- It never reads the node's TCP ports or files and never writes outside its data directory and the results directory.

## Limits

- Node-to-client gives no random block access: a fetch opens a chain-sync session at the block before the wanted one, and its time includes the connection.
- The sizes are the bytes of the encoded keys and values, before RocksDB compresses them; the size of the database directory is reported beside them.
- The output size is the span of the output in the block's body; for Byron it is the ledger's own encoding.
- The time of a fetch is split into three stages, each ending after its work has been done: the index read, the block read from the node (which includes the connection), and the extraction of the transaction from the block, including its identifier and bytes.
