# lockness-services constitution

## Purpose

This repository is the canonical [Lockness](https://github.com/lambdasistemi/lockness) ledger provider. It runs its own node and follows the chain, stores ledger content, maintains authenticated indexes, handles rollback, retains chain-point views, and serves the answers to the Lockness chain-reading seam's operations in the Lockness data format, each with its evidence. Consumers reach it through [haskell-lockness](https://github.com/lambdasistemi/haskell-lockness), exactly as they reach the layer-zero [koios-lockness](https://github.com/lambdasistemi/koios-lockness), and verify its answers against anchor roots they accept.

The seam, its operations, its data format and its proof kinds are defined in Lockness ([issue 43](https://github.com/lambdasistemi/lockness/issues/43)). This repository implements that definition; it does not own it.

Its first outcome is a measurement: how much time and space it takes to serve the seam with evidence, on real chain data.

## Core principles

1. **Documentation, specifications, vision and acceptance outrank implementation.** Code is regenerable from a good record; the record is not regenerable from code. Every change ships its documentation in the same diff. Acceptance is written in user-visible terms before code. When scope is cut, implementation is cut, never the record.

2. **Lockness is the authority.** Every operation, encoded object, proof kind and refusal served here corresponds to a definition in Lockness. A need Lockness does not cover goes to Lockness first, as an issue with evidence; it is never invented here.

3. **Measure before promising.** No capability (an index, a retained view, a proof kind, a history archive) is offered until its time and space cost has been measured on real chain data. Every number is reproducible from a committed command, names the network, the chain point and the hardware, and separates initial sync, steady-state following, rollback, storage and per-request cost. An estimate is labelled as an estimate.

4. **Evidence or refusal.** An answer either carries the evidence its declared profile promises or is refused by name. A view that is not retained, a point that is not served, or an index that is not complete is an explicit refusal, never a partial answer presented as complete. A session never silently changes chain point.

5. **Untrusted for correctness.** This provider's own roots never stand in for an anchor's. Terminals verify its answers against roots they accept independently; nothing here asks to be trusted.

6. **Exact encoding.** Every answer is valid against the Lockness CDDL and decodes in haskell-lockness. Ledger bytes are carried as received and never re-encoded. The Lockness example corpus is part of the test suite.

7. **Application independence.** The provider knows ledger objects, not applications. No registry, checkpoint or other application meaning lives here.

8. **Reuse the generic engine.** Chain following, commitments and proofs reuse [cardano-utxo-csmt](https://github.com/lambdasistemi/cardano-utxo-csmt), [cardano-stake-csmt](https://github.com/lambdasistemi/cardano-stake-csmt) and [haskell-mts](https://github.com/lambdasistemi/haskell-mts); ledger state (protocol parameters, stake) comes from the node over node-to-client or from the reference ledger library. What belongs to the engine is built in the engine's repository, not copied here.

## Development

- Haskell with Nix flakes; GHC 9.12.3; `just` recipes; fourmolu and hlint enforced in CI; every package passes `cabal check`.
- Every change lands through an issue-backed pull request. Merge with a merge commit; every commit is signed.
- Every CI check is a required status check. `just ci` runs locally what hosted CI runs.
- Design, measurements, tests, CI, deployment and release are reported separately.

## Governance

This constitution changes only through a reviewed pull request that states the reason. A change to the seam's operations, data format or proof kinds is made in Lockness first and followed here; never the reverse.
