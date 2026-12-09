#!/usr/bin/env bash
# Measure fetching a transaction by its identifier through the archive.
#
# usage: archive-fetch-sample.sh <network> <n>
# Environment: ARCHIVE_SCAN (default "nix run .#archive-scan --"), SEED (default
# 1), SIZING_ROOT, RESULTS_DIR.
#
# Draws n identifiers from the index of <root>/<network>/archive/db with the
# recorded seed (a random key, then the first indexed identifier at or after it)
# and fetches each: index lookup, block read from the node through its
# node-to-client socket, extraction. Writes <results>/<network>/archive-index-requests.json
# with the nearest-rank percentiles of each stage in milliseconds and of the
# transaction size, over the fetches that were answered, and the raw observation
# of every fetch, archive-index-requests.tsv, named by its sha256. A fetch the
# archive or the node refused is counted apart and left out of every statistic.
# A scanner that fails, or a sample with no fetch answered, writes nothing.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

network=${1:-}
count=${2:-}
check_network "$network"
[[ $count =~ ^[1-9][0-9]*$ ]] || die "the number of transactions must be a positive integer"
seed=${SEED:-1}
[[ $seed =~ ^[0-9]+$ ]] || die "SEED must be a number"
data=$(archive_dir "$network")
[[ -d $data/db ]] || die "no archive database at $data/db"
hardware=$(hardware_id)

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
scan=${ARCHIVE_SCAN:-nix run .#archive-scan --}
# shellcheck disable=SC2086
$scan fetch-sample --network "$network" --database "$data/db" --count "$count" --seed "$seed" \
  --output "$stage/archive-index-requests.tsv" >"$stage/answer.json" || die "the scanner failed"
jq -e '.chain_point | type == "object"' "$stage/answer.json" >/dev/null || die "the archive holds no block"

awk -F'\t' 'NR > 1 && $2 == "ok"' "$stage/archive-index-requests.tsv" >"$stage/answered.tsv"
[[ -s $stage/answered.tsv ]] || die "none of the $count fetches was answered"
stat() {  # <column number> <scale>: nearest-rank percentiles of a column
  cut -f"$1" "$stage/answered.tsv" | jq -Rs --argjson scale "$2" '
    def rank($q; $a): $a[(($q * ($a | length)) | ceil) - 1];
    split("\n") | map(select(length > 0) | tonumber * $scale) | sort as $a
    | {p50: rank(0.5; $a), p90: rank(0.9; $a), p99: rank(0.99; $a), max: ($a | last)}'
}
jq -S -n --arg network "$network" --arg hardware "$hardware" --argjson count "$count" --argjson seed "$seed" \
  --slurpfile answer "$stage/answer.json" \
  --arg rawsha "$(sha256sum "$stage/archive-index-requests.tsv" | cut -d' ' -f1)" \
  --argjson bytes "$(stat 5 1)" --argjson index "$(stat 6 1000)" --argjson block "$(stat 7 1000)" \
  --argjson extract "$(stat 8 1000)" --argjson total "$(stat 9 1000)" '
  $answer[0] as $a
  | {recipe: "archive-fetch-sample \($network) \($count)", network: $network, part: "archive-index",
     status: "measured", chain_point: $a.chain_point, hardware: $hardware, requested: $count, seed: $seed,
     answered: $a.answered, refused: $a.refused,
     transaction_bytes: $bytes,
     latency_ms: {index: $index, block: $block, extract: $extract, total: $total},
     raw: [{file: "archive-index-requests.tsv", sha256: $rawsha}]}' >"$stage/archive-index-requests.json"
publish "$network" "$stage" archive-index-requests.tsv archive-index-requests.json
