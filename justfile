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

# Record answer size, proof size and latency for n outputs
request-sample network n:
    bash scripts/request-sample.sh {{network}} {{n}}

# Regenerate the tables of docs/sizing.md from docs/results
report:
    bash scripts/report.sh

# Run locally what the hosted workflow runs: every check of the flake, then the report regenerated with no change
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

# Fetch the real blocks the tests read (needs the node socket of each network)
fetch-fixtures:
    bash scripts/fetch-fixtures.sh

# Scan a network into the archive database: network, optionally a start slot and block hash
archive-scan network *from:
    bash scripts/archive-scan.sh {{network}} {{from}}

# Count the entries and bytes of every column of the archive database
archive-sizes network:
    bash scripts/archive-sizes.sh {{network}}

# Fetch n transactions drawn from the index and time each stage
archive-fetch-sample network n:
    bash scripts/archive-fetch-sample.sh {{network}} {{n}}

# Walk, read back and replay the lineages of a policy
lineage-sample network policy:
    bash scripts/lineage-sample.sh {{network}} {{policy}}

# Storage and read latency of the retained chain points for four sampling intervals (environment: UNDO_RATE_PER_S, RATE_SOURCE, NODE_BYTES, NODE_BYTES_SOURCE, ARCHIVE_DIR)
retained-curve network:
    bash scripts/retained-curve.sh {{network}}

# Operations, bytes and time to undo the last 2160 blocks (environment: UNDO_RATE_PER_S, RATE_SOURCE, ARCHIVE_DIR)
rollback-depth network:
    bash scripts/rollback-depth.sh {{network}}

# Which configurations fit on the measuring host and on the machines of a sizes file
fits network sizes:
    bash scripts/fits.sh {{network}} {{sizes}}
