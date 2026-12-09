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
# Writes <results>/<network>/archive-index-sync.json with the duration, the counts
# and the chain point of the last block, and the raw summary of the scanner,
# archive-scan-summary.txt, which the result names with its sha256. A scan whose
# output directory records more than one invocation, or none, publishes no duration
# and no totals: its cell reads "pending (scan resumed; total time not measured)".
# A scan that does not reach the tip, a scanner that fails, a free space below the floor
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

data=$root/$network/archive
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
# The scanner records every invocation over the directory; the time and the counts of a
# summary cover the last one only. A directory without that record (written by a build
# that did not keep it) is taken as resumed, unless the run's own files prove it was one
# process: run.env names the process, continuity.tsv (one row a minute, written by the
# operator) shows that process alive without a gap, and the summary written at the tip
# ends after the last row. The receipt of that check is published beside the result.
invocations=$(jq -r '.invocations // empty' "$summary")
[[ -z $invocations || $invocations =~ ^[0-9]+$ ]] || die "the scanner records its invocations as $invocations"
receipt_files=()
if [[ -z $invocations ]]; then
  runenv_field() { sed -n "s/^$1=//p" "$runenv" 2>/dev/null | head -n 1; }
  continuity=$data/continuity.tsv
  jq -n --arg start "$(runenv_field start_utc)" --arg pid "$(runenv_field scanner_pid)" \
    --arg proc "$(runenv_field proc_start)" --arg command "$(runenv_field command)" \
    --arg cont_sha "$([[ -f $continuity ]] && sha256sum "$continuity" | cut -d' ' -f1 || true)" \
    --arg sum_sha "$(sha256sum "$summary" | cut -d' ' -f1)" \
    --rawfile cont "$([[ -f $continuity ]] && echo "$continuity" || echo /dev/null)" \
    --slurpfile s "$summary" '
    $s[0] as $r
    | ($cont | split("\n") | map(select(length > 0))) as $lines
    | ($lines | length > 0 and .[0] == "utc\tpid\tproc_start\talive\tslot") as $header
    | [ $lines[1:][] | split("\t")
        | {utc: .[0], pid: .[1], proc_start: .[2], alive: .[3], slot: (.[4] | tonumber? // null), fields: length} ] as $rows
    | def secs: (. // "") | (try fromdateiso8601 catch null);
      ($rows | map(select(.alive == "1"))) as $alive
    | ($alive | last) as $last_alive
    | ([range(1; $rows | length) | ($rows[.].utc | secs) - ($rows[. - 1].utc | secs)] ) as $gaps
    | ([ (if ($start | secs) == null then "run.env has no start_utc" else empty end),
         (if ($pid | test("^[0-9]+$") | not) then "run.env has no scanner_pid" else empty end),
         (if ($proc | test("^[0-9]+$") | not) then "run.env has no proc_start" else empty end),
         (if ($command | length) == 0 then "run.env has no command" else empty end),
         (if $cont_sha == "" then "continuity.tsv is missing" else empty end),
         (if $cont_sha != "" and ($header | not) then "continuity.tsv has not the header utc pid proc_start alive slot" else empty end),
         (if $header and ($rows | length) == 0 then "continuity.tsv has no row" else empty end),
         (if ($rows | any(.fields != 5 or (.utc | secs) == null or .slot == null)) then "continuity.tsv has a malformed row" else empty end),
         (if ($rows | any(.pid != $pid or .proc_start != $proc)) then "a row of continuity.tsv names another process than run.env" else empty end),
         (if ($rows | to_entries | any(.value.alive != "1" and (.value.alive != "0" or .key != (($rows | length) - 1)))) then "a row of continuity.tsv shows the process not alive before the last row" else empty end),
         (if $header and ($alive | length) == 0 then "no row of continuity.tsv shows the process alive" else empty end),
         (if ($gaps | any(. == null or . > 300)) then "continuity.tsv has a gap over 5 minutes or a row out of order" else empty end),
         (if ($r.reached_tip != true) or (($r.last | type) != "object") then "the summary does not end at the tip" else empty end),
         (if $last_alive != null and (($r.last.slot // 0) <= $last_alive.slot) then "the end point of the summary does not lie after the last row showing the process alive" else empty end)
       ]) as $reasons
    | {recipe: "archive-invocation", accepted: ($reasons | length == 0), reasons: $reasons,
       run_env: {start_utc: $start, scanner_pid: $pid, proc_start: $proc, command: $command},
       continuity: {file: "archive-continuity.tsv", sha256: $cont_sha, rows: ($rows | length),
                    first_utc: ($rows | first | .utc), last_utc: ($rows | last | .utc),
                    largest_gap_s: ($gaps | max // 0), last_alive_slot: ($last_alive | .slot)},
       summary: {file: "archive-scan-summary.txt", sha256: $sum_sha, started_utc: $r.started_utc, finished_utc: $r.finished_utc,
                 first: $r.first, last: $r.last},
       start: {utc: $start, chain_point: $r.first}, end: {utc: $r.finished_utc, chain_point: $r.last}}' |
    jq -S . >"$stage/archive-invocation.json"
  receipt_files=(archive-invocation.json)
  if [[ -f $continuity ]]; then
    cp "$continuity" "$stage/archive-continuity.tsv"
    receipt_files+=(archive-continuity.tsv)
  fi
  if jq -e '.accepted' "$stage/archive-invocation.json" >/dev/null; then invocations=1; fi
fi
raw_names=$(printf '%s\n' archive-scan-summary.txt "${receipt_files[@]}")
raw=$(for name in $raw_names; do printf '%s\t%s\n' "$name" "$(sha256sum "$stage/$name" | cut -d' ' -f1)"; done |
  jq -R -s '[split("\n")[] | select(length > 0) | split("\t") | {file: .[0], sha256: .[1]}]')
jq -n --arg network "$network" --arg hardware "$hardware" --arg policy "$POLICY" --argjson window "$WINDOW_START_SLOT" \
  --argjson invocations "${invocations:-null}" --argjson raw "$raw" --arg source "${receipt_files[0]:+provenance-receipt}" \
  --slurpfile s "$summary" '
  $s[0] as $r
  | {recipe: "archive-scan \($network)", network: $network, part: "archive-index", status: "measured",
     chain_point: $r.last, hardware: $hardware, invocations: $invocations,
     live_outputs: $r.live_outputs, policy: $policy, window_start_slot: $window, raw: $raw}
  + (if $invocations == 1 then
       {started_utc: $r.started_utc, finished_utc: $r.finished_utc,
        duration_s: ($r.seconds | round), duration_resolution_s: 0,
        blocks: $r.blocks, transactions: $r.transactions, outputs_created: $r.outputs_created}
       + (if $source != "" then {invocations_source: $source} else {} end)
     else
       {pending_reason: (if $invocations == null then "no invocation record" else "scan resumed; total time not measured" end),
        last_invocation: {started_utc: $r.started_utc, finished_utc: $r.finished_utc, seconds: $r.seconds,
                          blocks: $r.blocks, transactions: $r.transactions, outputs_created: $r.outputs_created}}
     end)' | jq -S . >"$stage/archive-index-sync.json"
publish "$network" "$stage" archive-scan-summary.txt "${receipt_files[@]}" archive-index-sync.json
