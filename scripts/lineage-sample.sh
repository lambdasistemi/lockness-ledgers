#!/usr/bin/env bash
# Measure walking, reading back and replaying the lineages of a policy.
#
# usage: lineage-sample.sh <network> <policy>
# Environment: ARCHIVE_SCAN (default "nix run .#archive-scan --"), SIZING_ROOT,
# RESULTS_DIR.
#
# For every asset of the policy in <root>/<network>/archive/db: the walk from the
# live output of its newest transaction back to the mint, with its links, the
# transactions fetched and the time, and the readback of that output; then the
# replay of every transaction of the policy. Writes
# <results>/<network>/lineage-indexes-requests.json and the raw rows,
# lineage-indexes-requests.tsv, named by its sha256. A walk that does not reach
# the mint, a readback that fails or a replay that is not complete is counted in
# the result as it is, never as a success. A scanner that fails, or a policy with
# no asset in the archive, writes nothing.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

network=${1:-}
policy=${2:-}
check_network "$network"
[[ $policy =~ ^[0-9a-f]{56}$ ]] || die "the policy is 56 hexadecimal digits"
data=$(archive_dir "$network")
[[ -d $data/db ]] || die "no archive database at $data/db"
hardware=$(hardware_id)

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
scan=${ARCHIVE_SCAN:-nix run .#archive-scan --}
# shellcheck disable=SC2086
$scan lineage-sample --network "$network" --database "$data/db" --policy "$policy" \
  --output "$stage/lineage-indexes-requests.tsv" >"$stage/answer.json" || die "the scanner failed"
jq -e '(.chain_point | type == "object") and .assets > 0' "$stage/answer.json" >/dev/null || die "the archive holds no asset of the policy"

tsv=$stage/lineage-indexes-requests.tsv
jq -S -n --arg network "$network" --arg hardware "$hardware" --arg policy "$policy" \
  --slurpfile answer "$stage/answer.json" \
  --arg rawsha "$(sha256sum "$tsv" | cut -d' ' -f1)" \
  --argjson walks "$(awk -F'\t' '$2 == "walk" { printf "{\"asset\":\"%s\",\"outcome\":\"%s\",\"links\":%d,\"bytes\":%d,\"seconds\":%s}\n", $1, $3, $4, $5, $6 }' "$tsv" | jq -s .)" \
  --argjson readbacks "$(awk -F'\t' '$2 == "readback" { printf "{\"asset\":\"%s\",\"outcome\":\"%s\",\"output_bytes\":%s,\"tx_bytes\":%s,\"seconds\":%s}\n", $1, $3, ($4 == "" ? "null" : $4), ($5 == "" ? "null" : $5), ($6 == "" ? "null" : $6) }' "$tsv" | jq -s .)" \
  --argjson replay "$(awk -F'\t' '$2 == "replay" { printf "{\"outcome\":\"%s\",\"transactions\":%d,\"bytes\":%d,\"seconds\":%s}\n", $3, $4, $5, $6 }' "$tsv" | jq -s '.[0]')" '
  $answer[0] as $a
  | {recipe: "lineage-sample \($network) \($policy)", network: $network, part: "lineage-indexes",
     status: "measured", chain_point: $a.chain_point, hardware: $hardware, policy: $policy,
     assets: $a.assets,
     walks: {count: ($walks | length), reached_mint: ($walks | map(select(.outcome == "mint")) | length),
             not_reached: ($walks | map(select(.outcome != "mint")) | length),
             links: ($walks | map(.links)), seconds: ($walks | map(.seconds))},
     readbacks: {count: ($readbacks | length), failed: ($readbacks | map(select(.outcome != "ok")) | length),
                 output_bytes: ($readbacks | map(.output_bytes)), seconds: ($readbacks | map(.seconds))},
     replay: $replay,
     raw: [{file: "lineage-indexes-requests.tsv", sha256: $rawsha}]}' >"$stage/lineage-indexes-requests.json"
publish "$network" "$stage" lineage-indexes-requests.tsv lineage-indexes-requests.json
