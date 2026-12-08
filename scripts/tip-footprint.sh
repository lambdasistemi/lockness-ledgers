#!/usr/bin/env bash
# Record the footprint of the address-tree service of a network at the tip.
#
# usage: tip-footprint.sh <network>
# Writes <results>/<network>/address-tree-tip.json.
#
# A service whose /ready answers ready: true yields status measured: the size
# of its database directory, the resident memory of its latest sample, the
# number of UTxO changes it reports, and the block it last processed. A service
# that is not ready yields status in-progress with its processed slot and no
# footprint. The service does not expose a leaf count; none is recorded.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

network=${1:-}
check_network "$network"
base=$root/$network
hardware=$(hardware_id)
api=$(api_url "$network")

ready=$(api_json "$api/ready")
point=$(service_point "$api")

if [[ $(jq '.ready' <<<"$ready") != true ]]; then
  result=$(jq -n --arg network "$network" --arg hardware "$hardware" --argjson point "$point" --argjson ready "$ready" '
    {recipe: "tip-footprint \($network)", network: $network, part: "address-tree", status: "in-progress",
     chain_point: $point, hardware: $hardware, processed_slot: $ready.processedSlot}')
else
  [[ -d $base/db ]] || die "no database directory at $base/db"
  db_bytes=$(du -sb "$base/db" | cut -f1)
  sample=$(tail -n 1 "$base/samples.tsv")
  metrics=$(api_json "$api/metrics")
  result=$(jq -n --arg network "$network" --arg hardware "$hardware" --argjson point "$point" \
    --argjson db "$db_bytes" --arg sample "$sample" --argjson metrics "$metrics" '
    ($sample | split("\t")) as $s
    | {recipe: "tip-footprint \($network)", network: $network, part: "address-tree", status: "measured",
       chain_point: $point, hardware: $hardware, db_bytes: $db}
      + (try ({rss_kb: ($s[2] | tonumber), rss_sampled_utc: $s[0]}) catch {})
      + (if ($metrics.utxoChangesCount | type) == "number" then {utxo_changes_count: $metrics.utxoChangesCount} else {} end)')
fi

write_result "$network" address-tree-tip.json "$result"
