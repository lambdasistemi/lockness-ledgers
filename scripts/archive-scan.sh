#!/usr/bin/env bash
# Scan a network into the archive database and record what it cost.
#
# usage: archive-scan.sh <network> [<from slot> <from block hash>]
# Environment: ARCHIVE_SCAN (default "nix run .#archive-scan --"), the scanner
# executable; POLICY (hexadecimal policy identifier) and WINDOW_START_SLOT (the
# first slot of the change stream, the start of the last ten epochs), both
# required for the first launch of a data directory and, when given later, equal
# to the recorded ones; MIN_FREE_GB (default 30, the free space of the data
# volume below which nothing is started and nothing is published); SIZING_ROOT,
# RESULTS_DIR.
#
# The scan follows the node of the network through its node-to-client socket
# from the origin, or from the stated point, to the chain tip, and keeps the
# database, the change stream, the block statistics and the list of live outputs
# under <root>/<network>/archive/. The first launch records its command line in
# <root>/<network>/archive/run.env (command=...); every later launch runs exactly
# that command, so a resume cannot change the policy, the window or the build.
# Writes <results>/<network>/archive-index-sync.json with the chain point of the last
# block and the raw summary of the scanner, archive-scan-summary.txt, which the result
# names with its sha256. No duration is published: the cell reads "pending (initial-scan
# time published separately)". A scan that does not reach the tip, a scanner that fails, a free space below the floor
# before the start or after the scanner has exited, or a missing setting writes
# nothing.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

network=${1:-}
check_network "$network"
from=()
if [[ $# -ge 2 ]]; then
  [[ ${2:-} =~ ^[0-9]+$ && ${3:-} =~ ^[0-9a-f]{64}$ ]] || die "the start point is a slot and a block hash"
  from=(--from-slot "$2" --from-hash "$3")
fi

data=$(archive_dir "$network")
mkdir -p "$data"
min_free_gb=${MIN_FREE_GB:-30}
floor_bytes=$((min_free_gb * 1024 * 1024 * 1024))
# the free space in bytes: a figure rounded to whole GiB could pass a floor it is below
free_bytes() { df -B1 --output=avail "$data" | tail -n 1 | tr -d ' '; }
free=$(free_bytes)
[[ $free =~ ^[0-9]+$ ]] || die "the free space under $data cannot be read"
(( free >= floor_bytes )) || die "$free bytes are free under $data, below the floor of $floor_bytes bytes ($min_free_gb GiB)"
hardware=$(hardware_id)

runenv=$data/run.env
if [[ -s $runenv ]]; then
  command_line=$(sed -n 's/^command=//p' "$runenv" | head -n 1)
  [[ -n $command_line ]] || die "$runenv records no command"
  read -ra argv <<<"$command_line"
  recorded_policy=
  recorded_window=
  for ((i = 0; i < ${#argv[@]} - 1; i++)); do
    case ${argv[i]} in
      --policy) recorded_policy=${argv[i + 1]} ;;
      --window-start-slot) recorded_window=${argv[i + 1]} ;;
    esac
  done
  POLICY=${POLICY:-$recorded_policy}
  WINDOW_START_SLOT=${WINDOW_START_SLOT:-$recorded_window}
  [[ $POLICY == "$recorded_policy" ]] || die "POLICY differs from the one recorded in $runenv"
  [[ $WINDOW_START_SLOT == "$recorded_window" ]] || die "WINDOW_START_SLOT differs from the one recorded in $runenv"
else
  [[ -n ${POLICY:-} && $POLICY =~ ^[0-9a-f]{56}$ ]] || die "POLICY must be a policy identifier of 56 hexadecimal digits"
  [[ ${WINDOW_START_SLOT:-} =~ ^[0-9]+$ ]] || die "WINDOW_START_SLOT must be a slot number"
  # shellcheck disable=SC2206
  scan=(${ARCHIVE_SCAN:-nix run .#archive-scan --})
  argv=("${scan[@]}" scan --network "$network" --database "$data/db" --output-dir "$data"
    --policy "$POLICY" --window-start-slot "$WINDOW_START_SLOT" --stop-at-tip --disk-floor-gib "$min_free_gb" "${from[@]}")
  {
    printf 'start_utc=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'policy=%s\nwindow_start_slot=%s\n' "$POLICY" "$WINDOW_START_SLOT"
    printf 'command=%s\n' "${argv[*]}"
  } >"$runenv"
fi

"${argv[@]}" >/dev/null || die "the scanner failed"

free=$(free_bytes)
[[ $free =~ ^[0-9]+$ ]] || die "the free space under $data after the scan cannot be read: nothing is published"
(( free >= floor_bytes )) || die "$free bytes are free under $data after the scan, below the floor of $floor_bytes bytes ($min_free_gb GiB): nothing is published"

summary=$data/scan-summary.json
[[ -s $summary ]] || die "the scanner left no summary"
jq -e '.reached_tip == true and (.last | type == "object")' "$summary" >/dev/null || die "the scan ended before the tip"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cp "$summary" "$stage/archive-scan-summary.txt"
# The initial-scan time is not published by this recipe: a scan may have been stopped and
# resumed, and the summary covers its last invocation only. Everything else is published, and
# the cell of the report reads "pending (initial-scan time published separately)".
sha=$(sha256sum "$stage/archive-scan-summary.txt" | cut -d' ' -f1)
jq -n --arg network "$network" --arg hardware "$hardware" --arg policy "$POLICY" --argjson window "$WINDOW_START_SLOT" \
  --arg sha "$sha" --slurpfile s "$summary" '
  $s[0] as $r
  | {recipe: "archive-scan \($network)", network: $network, part: "archive-index", status: "measured",
     chain_point: $r.last, hardware: $hardware,
     live_outputs: $r.live_outputs, policy: $policy, window_start_slot: $window,
     pending_reason: "initial-scan time published separately",
     raw: [{file: "archive-scan-summary.txt", sha256: $sha}]}' | jq -S . >"$stage/archive-index-sync.json"
publish "$network" "$stage" archive-scan-summary.txt archive-index-sync.json
