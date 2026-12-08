#!/usr/bin/env bash
# Measure what the address-tree service answers for n outputs of its live set.
#
# usage: request-sample.sh <network> <n> [<output list>]
# The output list has one "<transaction id>#<index> <address>" per line
# (default <root>/<network>/outputs-sample.txt). n of its lines are drawn with
# a recorded seed (SEED, default 1). SAMPLE_SOURCE is required: it says how the
# list was produced. Writes <results>/<network>/address-tree-requests.json.
#
# For each drawn output: GET /proof/<id>/<index> and, when the service holds the
# output, GET /utxos-by-address/<address>. A 404 for the proof means the output
# is no longer in the live set: it is counted as not_live and is left out of
# every size and every latency. Any other status than 200 stops the recipe with
# no result. The chain point is read from the service before and after the run:
# when it moved, the result is status tip-moved with both points and no sizes. A
# service not ready yields status in-progress with its processed slot.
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

ready=$(api_json "$api/ready")
point_before=$(service_point "$api")

if [[ $(jq '.ready' <<<"$ready") != true ]]; then
  result=$(jq -n --arg network "$network" --arg hardware "$hardware" --argjson point "$point_before" --argjson ready "$ready" '
    {recipe: "request-sample \($network)", network: $network, part: "address-tree", status: "in-progress",
     chain_point: $point, hardware: $hardware, processed_slot: $ready.processedSlot}')
  write_result "$network" address-tree-requests.json "$result"
  exit 0
fi

[[ $(wc -l <"$list") -ge $count ]] || die "$list holds fewer than $count outputs"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
shuf -n "$count" --random-source=<(yes "$seed" 2>/dev/null) "$list" >"$tmp/drawn"

: >"$tmp/proof.tsv"
: >"$tmp/address.tsv"
not_live=0
while read -r output address; do
  tx=${output%%#*}
  ix=${output##*#}
  read -r status bytes seconds < <(curl -s -m 30 -o /dev/null -w '%{http_code} %{size_download} %{time_total}\n' "$api/proof/$tx/$ix")
  case $status in
    200) printf '%s\t%s\n' "$bytes" "$seconds" >>"$tmp/proof.tsv" ;;
    404) not_live=$((not_live + 1)); continue ;;
    *) die "GET $api/proof/$tx/$ix answered $status" ;;
  esac
  read -r status bytes seconds < <(curl -s -m 30 -o /dev/null -w '%{http_code} %{size_download} %{time_total}\n' "$api/utxos-by-address/$address")
  [[ $status == 200 ]] || die "GET $api/utxos-by-address/$address answered $status"
  printf '%s\t%s\n' "$bytes" "$seconds" >>"$tmp/address.tsv"
done <"$tmp/drawn"

point_after=$(service_point "$api")
answered=$(wc -l <"$tmp/proof.tsv")

common=$(jq -n --arg network "$network" --arg hardware "$hardware" --argjson count "$count" \
  --argjson before "$point_before" --argjson after "$point_after" \
  --arg source "$SAMPLE_SOURCE" --arg sha "$(sha256sum "$list" | cut -d' ' -f1)" --argjson seed "$seed" \
  --argjson answered "$answered" --argjson not_live "$not_live" \
  --argjson drawn "$(cut -d' ' -f1 "$tmp/drawn" | jq -R . | jq -s .)" '
  {recipe: "request-sample \($network) \($count)", network: $network, part: "address-tree",
   chain_point: $before, hardware: $hardware, outputs: $count, drawn: $drawn,
   answered: $answered, not_live: $not_live, source: $source, list_sha256: $sha, seed: $seed}
  | if $before != $after then . + {status: "tip-moved", chain_point_after: $after}
    else . + {status: "measured", chain_point_after: $after} end')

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
  result=$(jq -n --argjson common "$common" --argjson proof "$(stats "$tmp/proof.tsv" bytes)" \
    --argjson address "$(stats "$tmp/address.tsv" answer_bytes)" \
    '$common + {proof: $proof, utxos_by_address: $address}')
fi

write_result "$network" address-tree-requests.json "$result"
