default:
    @just --list

# Record the hardware the measurements run on
host-facts:
    bash scripts/host-facts.sh

# Start a sync of the address tree: network, API port, binary or image reference
sync-start network port target:
    bash scripts/sync-start.sh {{network}} {{port}} {{target}}

# Summarise the running sync of a network
sync-summary network:
    bash scripts/sync-summary.sh {{network}}

# Record disk, memory and UTxO changes of a network service at the tip
tip-footprint network:
    bash scripts/tip-footprint.sh {{network}}

# Record answer size, proof size and latency for n outputs, drawn from the list of outputs when one is given
request-sample network n *list:
    bash scripts/request-sample.sh {{network}} {{n}} "{{list}}"

# Regenerate the tables of docs/sizing.md from docs/results
report:
    bash scripts/report.sh

# Run locally what the hosted workflow runs: every check of the flake, the report regenerated with no change, then the devnet test
ci:
    #!/usr/bin/env bash
    set -euo pipefail
    nix flake check --no-build
    names=$(nix eval --json .#checks.x86_64-linux --apply builtins.attrNames | jq -r '.[]')
    if [[ -z $names ]]; then
        echo "ci: the flake lists no checks; refusing to report success" >&2
        exit 1
    fi
    mapfile -t checks <<<"$names"
    for check in "${checks[@]}"; do
        nix build -L ".#checks.x86_64-linux.$check"
    done
    nix develop -c just report
    git diff --exit-code docs/sizing.md
    nix run --quiet .#devnet

# Fetch the real blocks the tests read (needs the node socket of each network)
fetch-fixtures:
    bash scripts/fetch-fixtures.sh

# Scan a network into the archive database: network, optionally a start slot and block hash
archive-scan network *from:
    bash scripts/archive-scan.sh {{network}} {{from}}

# Count the entries and bytes of every column of the archive database
archive-sizes network:
    bash scripts/archive-sizes.sh {{network}}

# How long the initial scan took, published only when one process is seen to have run all of it
archive-duration network:
    bash scripts/archive-duration.sh {{network}}

# Fetch n transactions drawn from the index and time each stage
archive-fetch-sample network n:
    bash scripts/archive-fetch-sample.sh {{network}} {{n}}

# Walk, read back and replay the lineages of a policy
lineage-sample network policy:
    bash scripts/lineage-sample.sh {{network}} {{policy}}

# Which configurations fit on the measuring host and on the machines of a sizes file
fits network sizes:
    bash scripts/fits.sh {{network}} {{sizes}}

# Tool, not a guarantee: run the devnet test as the hosted job does, starting a node and following it to its tip
devnet:
    nix run --quiet .#devnet
