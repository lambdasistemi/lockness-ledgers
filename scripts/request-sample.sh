#!/usr/bin/env bash
# Measure what the address-tree service answers for n outputs of its live set.
#
# usage: request-sample.sh <network> <n> [<output list>]
# The output list has one "<transaction id>#<index> <address>" per line
# (default <root>/<network>/outputs-sample.txt). n of its lines are drawn with
# a recorded seed (SEED, default 1). SAMPLE_SOURCE is required: it says how the
# list was produced. Writes <results>/<network>/address-tree-requests.json, the lines drawn from the list,
# address-tree-requests-drawn.txt (the result names the path of the list, its line count, its sha256 and the seed), and
# the raw observation of every request, address-tree-requests.tsv, which the
# result names with its sha256.
#
# For each drawn output: GET /proof/<id>/<index> and, when the service holds the
# output, GET /utxos-by-address/<address>. A 404 for the proof means the output
# is no longer in the live set: it is counted as not_live and is left out of
# every size and every latency. Any other status than 200, and any transfer that
# curl reports as failed or truncated, stops the recipe with no result. The chain
# point is read from the service before and after the run: when it moved, the
# result is status tip-moved with both points and no sizes. A service not ready
# yields status in-progress with its processed slot.
#
# Percentiles are nearest-rank over the answered outputs; latency is the
# transfer time curl reports, in milliseconds.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

network=${1:-}
count=${2:-}
check_network "$network"
[[ $count =~ ^[1-9][0-9]*$ ]] || die "the number of outputs must be a positive integer"
list=${3:-$root/$network/outputs-sample.txt}
[[ -n ${SAMPLE_SOURCE:-} ]] || die "SAMPLE_SOURCE must say how the output list was produced"
seed=${SEED:-1}
[[ $seed =~ ^[0-9]+$ ]] || die "SEED must be a number"
[[ -s $list ]] || die "no output list at $list"
hardware=$(hardware_id)
api=$(api_url "$network")

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

ready=$(api_json "$api/ready")
point_before=$(service_point "$api")

if [[ $(jq '.ready' <<<"$ready") != true ]]; then
  jq -n --arg network "$network" --arg hardware "$hardware" --argjson point "$point_before" --argjson ready "$ready" '
    {recipe: "request-sample \($network)", network: $network, part: "address-tree", status: "in-progress",
     chain_point: $point, hardware: $hardware, processed_slot: $ready.processedSlot}' |
    jq -S . >"$stage/address-tree-requests.json"
  publish "$network" "$stage" address-tree-requests.json
  rm -f "$results/$network/address-tree-requests.tsv" "$results/$network/address-tree-requests-drawn.txt"
  exit 0
fi

[[ $(wc -l <"$list") -ge $count ]] || die "$list holds fewer than $count outputs"
shuf -n "$count" --random-source=<(yes "$seed" 2>/dev/null) "$list" >"$stage/address-tree-requests-drawn.txt"

# one GET: prints "<status> <bytes> <seconds>"; a failed or truncated transfer is fatal
timed_get() {
  local out rc=0
  out=$(curl -s -m 30 -o /dev/null -w '%{http_code} %{size_download} %{time_total}' "$1") || rc=$?
  [[ $rc -eq 0 ]] || die "GET $1 failed (curl exit $rc)"
  echo "$out"
}

: >"$stage/proof.tsv"
: >"$stage/address.tsv"
raw=$stage/address-tree-requests.tsv
printf 'output\tendpoint\tstatus\tbytes\tseconds\n' >"$raw"
not_live=0
while read -r output address; do
  tx=${output%%#*}
  ix=${output##*#}
  observed=$(timed_get "$api/proof/$tx/$ix")
  read -r status bytes seconds <<<"$observed"
  printf '%s\tproof\t%s\t%s\t%s\n' "$output" "$status" "$bytes" "$seconds" >>"$raw"
  case $status in
    200) printf '%s\t%s\n' "$bytes" "$seconds" >>"$stage/proof.tsv" ;;
    404) not_live=$((not_live + 1)); continue ;;
    *) die "GET $api/proof/$tx/$ix answered $status" ;;
  esac
  observed=$(timed_get "$api/utxos-by-address/$address")
  read -r status bytes seconds <<<"$observed"
  printf '%s\taddress\t%s\t%s\t%s\n' "$output" "$status" "$bytes" "$seconds" >>"$raw"
  [[ $status == 200 ]] || die "GET $api/utxos-by-address/$address answered $status"
  printf '%s\t%s\n' "$bytes" "$seconds" >>"$stage/address.tsv"
done <"$stage/address-tree-requests-drawn.txt"

point_after=$(service_point "$api")
answered=$(wc -l <"$stage/proof.tsv")

common=$(jq -n --arg network "$network" --arg hardware "$hardware" --argjson count "$count" \
  --argjson before "$point_before" --argjson after "$point_after" \
  --arg source "$SAMPLE_SOURCE" --arg sha "$(sha256sum "$list" | cut -d' ' -f1)" --argjson seed "$seed" \
  --argjson answered "$answered" --argjson not_live "$not_live" \
  --arg rawsha "$(sha256sum "$raw" | cut -d' ' -f1)" \
  --arg listpath "$list" --argjson listlines "$(wc -l <"$list")" --arg drawnsha "$(sha256sum "$stage/address-tree-requests-drawn.txt" | cut -d' ' -f1)" \
  --argjson drawn "$(cut -d' ' -f1 "$stage/address-tree-requests-drawn.txt" | jq -R . | jq -s .)" '
  {recipe: "request-sample \($network) \($count)", network: $network, part: "address-tree",
   chain_point: $before, chain_point_after: $after, hardware: $hardware, outputs: $count, drawn: $drawn,
   answered: $answered, not_live: $not_live, source: $source, list_path: $listpath, list_lines: $listlines, list_sha256: $sha, seed: $seed,
   raw: [{file: "address-tree-requests.tsv", sha256: $rawsha}, {file: "address-tree-requests-drawn.txt", sha256: $drawnsha}],
   status: (if $before != $after then "tip-moved" else "measured" end)}')

if [[ $(jq -r .status <<<"$common") == tip-moved ]]; then
  result=$common
else
  [[ $answered -gt 0 ]] || die "none of the $count drawn outputs is in the live set; no sizes to report"
  stats() {  # <file> <bytes key>: nearest-rank statistics of the two columns
    jq -Rs --arg key "$2" '
      def rank($q; $a): $a[(($q * ($a | length)) | ceil) - 1];
      def stat($a): {p50: rank(0.5; $a), p90: rank(0.9; $a), p99: rank(0.99; $a), max: ($a | last)};
      split("\n") | map(select(length > 0) | split("\t") | map(tonumber)) as $rows
      | ($rows | map(.[0]) | sort) as $bytes
      | ($rows | map(.[1] * 1000 | . * 1000 | round / 1000) | sort) as $ms
      | {samples: ($rows | length), ($key): stat($bytes), latency_ms: stat($ms)}' "$1"
  }
  result=$(jq -n --argjson common "$common" --argjson proof "$(stats "$stage/proof.tsv" bytes)" \
    --argjson address "$(stats "$stage/address.tsv" answer_bytes)" \
    '$common + {proof: $proof, utxos_by_address: $address}')
fi

jq -S . <<<"$result" >"$stage/address-tree-requests.json"
publish "$network" "$stage" address-tree-requests.tsv address-tree-requests-drawn.txt address-tree-requests.json
