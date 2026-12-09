# Serving the seam from a devnet: address proofs and transaction lineage

Issue: https://github.com/lambdasistemi/lockness-ledgers/issues/11

## User story

As an application developer reading the chain through the Lockness seam, I point my application at a
lockness-ledgers provider running beside a devnet node, ask for the outputs at an address and receive them with a
proof I verify against the root, then ask for transactions by ID and walk the lineage of a token back to its mint,
checking that each transaction's bytes hash to the ID I asked for. I can run the whole journey locally and CI runs
it on every change.

## Design references

- lambdasistemi/lockness#43, section "Version one": state at a point is the UTxO set committed by cardano-utxo-csmt;
  history is reached by lineage walks over transactions served by ID without provider evidence.
- lambdasistemi/lockness#41: the client's lineage walk and its frontier of verified transactions.
- #10: the transactions-by-ID column family, written and rolled back with the trees.
- lambdasistemi/cardano-utxo-csmt#241: the embeddable indexer contract the composition follows.

## Acceptance criteria

- A devnet test, run in CI and locally with one command, starts a devnet node and a lockness-ledgers follower and
  observes the follower reach the node's tip.
- A transaction applied in a block is found by its ID at every later point and its bytes hash to that ID; after a
  rollback past its block it is not found; after the block is applied again it is (small generated chains).
- Address-tree and transaction reads at one point name the same point.
- Outputs at an address come with a proof that verifies against the address-tree root at that point; a tampered
  output or root fails verification.
- haskell-lockness's provider interface is served in process: outputs by address with proof, transactions by ID.
- A devnet end-to-end test submits a chain of transactions (one mints a token, a later one spends it), queries an
  address holding the token, verifies the proof, and walks the lineage back to the mint, checking each
  transaction's hash against its ID.
- A rollback on the devnet, if the harness can produce one, rolls the transaction index back with the trees;
  otherwise the documentation states the limit and the generated-chain tests cover rollback.

## Factual limits

- The transaction bytes are kept as a copy in their own column family: the simplest correct source on a devnet.
  This choice is provisional; #1 chooses the byte source by measurement on a fresh machine.
- Transport is in process only; the network transport is lambdasistemi/lockness#14.
