#!/usr/bin/env bash
# Scan a network into the archive database and record what it cost.
#
# usage: archive-scan.sh <network> [<from slot> <from block hash>]
# Environment: ARCHIVE_SCAN (default "nix run .#archive-scan --"), the scanner
# executable; POLICY (hexadecimal policy identifier, required: the policy whose
# transactions the filtered copy keeps); ADDRESSES (raw addresses in
# hexadecimal, separated by spaces; only for a scan from the origin);
# WINDOW_START_SLOT (required: the first slot of the change stream, the start of
# the last ten epochs); MIN_FREE_GB (default 30, the free space of the data
# volume below which nothing is started); SIZING_ROOT, RESULTS_DIR.
#
# The scan follows the node of the network through its node-to-client socket
# from the origin, or from the stated point, to the chain tip, and keeps the
# database, the change stream, the block statistics and the list of live outputs
# under <root>/<network>/archive/. A rerun resumes from where the database
# stopped. Writes <results>/<network>/archive-index-sync.json with the duration,
# the counts and the chain point of the last block, and the raw summary of the
# scanner, archive-scan-summary.txt, which the result names with its sha256.
# A scan that does not reach the tip, a scanner that fails, a free space below
# the floor or a missing setting writes nothing.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

network=${1:-}
check_network "$network"
[[ -n ${POLICY:-} && $POLICY =~ ^[0-9a-f]{56}$ ]] || die "POLICY must be a policy identifier of 56 hexadecimal digits"
[[ ${WINDOW_START_SLOT:-} =~ ^[0-9]+$ ]] || die "WINDOW_START_SLOT must be a slot number"
from=()
if [[ $# -ge 2 ]]; then
  [[ ${2:-} =~ ^[0-9]+$ && ${3:-} =~ ^[0-9a-f]{64}$ ]] || die "the start point is a slot and a block hash"
  from=(--from-slot "$2" --from-hash "$3")
fi
addresses=()
for address in ${ADDRESSES:-}; do
  [[ $address =~ ^[0-9a-f]+$ ]] || die "an address is hexadecimal"
  addresses+=(--address "$address")
done
if [[ ${#addresses[@]} -gt 0 && ${#from[@]} -gt 0 ]]; then
  die "address filters need a scan from the origin"
fi

data=$root/$network/archive
mkdir -p "$data"
min_free_gb=${MIN_FREE_GB:-30}
free_gb=$(df -B1G --output=avail "$data" | tail -n 1 | tr -d ' ')
[[ $free_gb -ge $min_free_gb ]] || die "$free_gb GiB are free under $data, below the floor of $min_free_gb GiB"
hardware=$(hardware_id)

scan=${ARCHIVE_SCAN:-nix run .#archive-scan --}
# shellcheck disable=SC2086
$scan scan --network "$network" --database "$data/db" --output-dir "$data" \
  --policy "$POLICY" --window-start-slot "$WINDOW_START_SLOT" --stop-at-tip \
  --disk-floor-gib "$min_free_gb" "${from[@]}" "${addresses[@]}" >/dev/null || die "the scanner failed"

summary=$data/scan-summary.json
[[ -s $summary ]] || die "the scanner left no summary"
jq -e '.reached_tip == true and (.last | type == "object")' "$summary" >/dev/null || die "the scan ended before the tip"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cp "$summary" "$stage/archive-scan-summary.txt"
jq -n --arg network "$network" --arg hardware "$hardware" --arg policy "$POLICY" --argjson window "$WINDOW_START_SLOT" \
  --arg sha "$(sha256sum "$stage/archive-scan-summary.txt" | cut -d' ' -f1)" --slurpfile s "$summary" '
  $s[0] as $r
  | {recipe: "archive-scan \($network)", network: $network, part: "archive-index", status: "measured",
     chain_point: $r.last, hardware: $hardware,
     started_utc: $r.started_utc, finished_utc: $r.finished_utc,
     duration_s: ($r.seconds | round), duration_resolution_s: 0,
     blocks: $r.blocks, transactions: $r.transactions, outputs_created: $r.outputs_created,
     live_outputs: $r.live_outputs, policy: $policy, window_start_slot: $window,
     raw: [{file: "archive-scan-summary.txt", sha256: $sha}]}' | jq -S . >"$stage/archive-index-sync.json"
publish "$network" "$stage" archive-scan-summary.txt archive-index-sync.json
