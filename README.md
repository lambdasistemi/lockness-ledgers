# lockness-services

As an operator of a Cardano application, serve the Lockness chain-reading seam with evidence: answers your terminals can verify against anchor roots they accept, so that no one has to trust you for correctness.

This service is the canonical [Lockness](https://github.com/lambdasistemi/lockness) ledger provider. It runs its own node, follows the chain, keeps authenticated indexes and chain-point views, and answers the seam's operations (open a session at a chain point, outputs by address, asset, transaction input or reference script, mint records, history, inclusion, protocol parameters, network time, tip) in the Lockness data format, with evidence.

## User stories

- An operator learns, before committing to run it, how much disk, memory and sync time each capability costs on preprod and mainnet.
- A terminal opens a session bound to a chain point it chose and receives answers with evidence; a point or view the provider does not retain is refused by name.
- An application switches from [koios-lockness](https://github.com/lambdasistemi/koios-lockness) to this provider without changing its code, through [haskell-lockness](https://github.com/lambdasistemi/haskell-lockness), and its answers become verifiable.

## Providers of the seam

| Provider | Snapshot at a chain point | Evidence |
|---|---|---|
| [koios-lockness](https://github.com/lambdasistemi/koios-lockness) | no | none |
| lockness-services (this repository) | yes | per Lockness proof kinds |

## Status

Measuring: the [constitution](.specify/memory/constitution.md) is in place and the first milestone is the sizing report: the time and space it takes to serve the seam with evidence. The [sizing report](https://lambdasistemi.github.io/lockness-services/sizing/) holds the tables, the cost of retaining chain points, the rollback row and the configurations that fit on one machine, generated from the committed results under `docs/results/`; each cell is measured, an estimate that links its derivation, or says why it is pending.

## License

Apache License 2.0. See [LICENSE](LICENSE).
