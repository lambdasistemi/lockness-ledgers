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

# Record disk, memory and leaf count of a network's service
tip-footprint network:
    bash scripts/tip-footprint.sh {{network}}

# Record answer size, proof size and latency for n outputs
request-sample network n:
    bash scripts/request-sample.sh {{network}} {{n}}

# Regenerate the tables of docs/sizing.md from docs/results
report:
    bash scripts/report.sh
