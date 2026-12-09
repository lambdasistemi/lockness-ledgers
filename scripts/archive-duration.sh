#!/usr/bin/env bash
# Publish the initial-scan time of an archive, and the result of the archive scan, from the files of its run.
#
# usage: archive-duration.sh <network>
# Environment: ARCHIVE_DIR (default archive), SIZING_ROOT, RESULTS_DIR.
#
# Reads <root>/<network>/<ARCHIVE_DIR>/{run.env, continuity.tsv, scan-summary.json, invocations.tsv}, the last
# being optional. The scan must have reached the tip. Every file is copied once and the result is computed from the
# copies; the copy of the summary keeps its modification time, which is recorded. Writes
# <results>/<network>/archive-index-sync.json whole: the chain point of the last block, the live outputs, the policy
# and the window of the run, and either the time or the reason for which no time is published.
#
# The time is the modification time of the summary minus the launch time, published only when the files prove one
# process from launch to summary: every row of the continuity record has the launch pid and process start time; no
# two consecutive rows are more than 300 s apart and the first is within 300 s of the launch; the summary was
# written before the first row that shows the process dead; the summary ends at or after the last slot a live row
# shows; and the invocation record, when there is one, holds one fresh start. The recipe never starts, stops or
# writes into the archive.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

network=${1:-}
check_network "$network"
data=$(archive_dir "$network")
[[ -s $data/run.env ]] || die "no run record at $data/run.env"
[[ -s $data/scan-summary.json ]] || die "no scan summary at $data/scan-summary.json"
hardware=$(hardware_id)

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
raw_files=()
for f in run.env scan-summary.json continuity.tsv invocations.tsv; do
  if [[ -s $data/$f ]]; then
    cp -p "$data/$f" "$stage/archive-index-$f"
    raw_files+=("archive-index-$f")
  fi
done
run_env=$stage/archive-index-run.env
summary=$stage/archive-index-scan-summary.json
jq -e '.reached_tip == true and (.last | type == "object")' "$summary" >/dev/null || die "the scan did not reach the tip"

launch_pid=$(sed -n 's/^scanner_pid=//p' "$run_env" | head -n 1)
launch_start=$(sed -n 's/^proc_start=//p' "$run_env" | head -n 1)
launch_utc=$(sed -n 's/^start_utc=//p' "$run_env" | head -n 1)
[[ $launch_pid =~ ^[0-9]+$ && $launch_start =~ ^[0-9]+$ && -n $launch_utc ]] || die "$data/run.env records no launch process and time"
launch_epoch=$(date -u -d "$launch_utc" +%s)
summary_epoch=$(stat -c %Y "$summary")
summary_utc=$(date -u -d "@$summary_epoch" +%Y-%m-%dT%H:%M:%SZ)

# the first condition that fails, as the reason; empty when the files prove one process
reason=
gap=0
if [[ ! -s $stage/archive-index-continuity.tsv ]]; then
  reason="no continuity record: one process from launch to summary is not proved"
else
  verdict=$(awk -F'\t' -v pid="$launch_pid" -v start="$launch_start" -v launch="$launch_epoch" -v summary="$summary_epoch" -v end_slot="$(jq '.last.slot' "$summary")" '
    function epoch(u,   c) { c = "date -u -d " u " +%s"; c | getline e; close(c); return e + 0 }
    NR == 1 { next }
    {
      t = epoch($1)
      if ($2 != pid) { print "R\tcontinuity row at " $1 " has pid " $2 ", not the launch pid " pid; exit }
      if ($3 != start) { print "R\tcontinuity row at " $1 " has process start time " $3 ", not the launch start time " start; exit }
      if (rows == 0 && t - launch > 300) { print "R\tno observation within 300 s of the launch: the first row is at " $1; exit }
      if (rows > 0 && t - previous > 300) { print "R\tgap of " t - previous " s between the rows at " previous_utc " and " $1 ", over 300 s"; exit }
      if (rows > 0 && t - previous > maxgap) maxgap = t - previous
      if ($4 == 0 && dead == 0) { dead = t; dead_utc = $1 }
      if ($4 == 1 && $5 ~ /^[0-9]+$/ && $5 + 0 > last_live) last_live = $5 + 0
      previous = t; previous_utc = $1; rows++
    }
    END {
      if (rows == 0) { print "R\tno continuity record: the file holds no row"; exit }
      if (dead == 0) { print "R\tno row after the summary shows the process ended"; exit }
      if (summary >= dead) { print "R\tthe summary was written at or after the first dead observation (" dead_utc ")"; exit }
      if (end_slot + 0 < last_live) { print "R\tthe summary ends at slot " end_slot ", before the last live slot " last_live; exit }
      print "G\t" maxgap + 0
    }' "$stage/archive-index-continuity.tsv")
  case $verdict in
    R*) reason=${verdict#R$'\t'} ;;
    G*) gap=${verdict#G$'\t'} ;;
  esac
fi
if [[ -z $reason && -s $stage/archive-index-invocations.tsv ]]; then
  if [[ $(wc -l <"$stage/archive-index-invocations.tsv") -ne 1 || $(cut -f2 "$stage/archive-index-invocations.tsv") != fresh ]]; then
    reason="the invocation record shows a resumed run, not one process from launch"
  fi
fi

command_line=$(sed -n 's/^command=//p' "$run_env" | head -n 1)
policy=$(grep -oE -- '--policy [0-9a-f]{56}' <<<"$command_line" | cut -d' ' -f2 || true)
window=$(grep -oE -- '--window-start-slot [0-9]+' <<<"$command_line" | cut -d' ' -f2 || true)
raw_json=$(for f in "${raw_files[@]}"; do jq -n --arg file "$f" --arg sha "$(sha256sum "$stage/$f" | cut -d' ' -f1)" '{file: $file, sha256: $sha}'; done | jq -s .)
jq -S -n --arg network "$network" --arg hardware "$hardware" --arg launch "$launch_utc" --arg summary_utc "$summary_utc" \
  --arg reason "$reason" --arg policy "$policy" --arg window "$window" --argjson gap "$gap" --argjson raw "$raw_json" \
  --argjson duration "$((summary_epoch - launch_epoch))" --slurpfile s "$summary" '
  $s[0] as $r
  | {recipe: "archive-duration \($network)", network: $network, part: "archive-index", status: "measured",
     chain_point: $r.last, hardware: $hardware, live_outputs: $r.live_outputs, started_utc: $launch, summary_mtime_utc: $summary_utc, raw: $raw}
    + (if $policy != "" then {policy: $policy} else {} end)
    + (if $window != "" then {window_start_slot: ($window | tonumber)} else {} end)
    + (if $reason == "" then {duration_s: $duration, duration_resolution_s: $gap} else {pending_reason: $reason} end)' >"$stage/archive-index-sync.json"
publish "$network" "$stage" "${raw_files[@]}" archive-index-sync.json
