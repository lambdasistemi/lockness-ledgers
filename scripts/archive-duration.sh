#!/usr/bin/env bash
# Record how long the initial scan of an archive took, when its record shows that one process did all of it.
#
# usage: archive-duration.sh <network>
# Environment: ARCHIVE_DIR (default archive, a plain directory name under <root>/<network>/), SIZING_ROOT,
# RESULTS_DIR.
#
# Reads four files of the archive directory: run.env, invocations.tsv, continuity.tsv and scan-summary.json. The
# duration is published only when every one of these holds; otherwise nothing is written and the recipe exits
# non-zero naming the first condition that fails.
#
#   summary      scan-summary.json is a JSON object that says the scan reached the tip and ran in one invocation,
#                gives started_utc and finished_utc as RFC 3339 UTC times with finished after started, gives a
#                positive number of seconds and the chain point of its last block.
#   invocations  invocations.tsv holds exactly one line, and the launch it records is fresh.
#   run.env      names scanner_pid and proc_start, both integers.
#   continuity   continuity.tsv (utc, pid, proc_start, alive, slot) is in time order and every row names that process;
#                the process is seen alive at least once; the first row is 0 to 300 s after started_utc and not after
#                finished_utc; consecutive rows are at most 300 s apart; no row shows the process alive after one
#                showed it gone; a row shows it alive at or after finished_utc, so the process that wrote the summary
#                is the one that was launched.
#
# The duration is finished_utc minus started_utc as the scanner wrote them, from its own clock: the resolution of
# the result is 0. The result, archive-index-sync.json, names the four files with their sha256 and each is copied
# beside it under the name archive-<file>. Every time is read as data by jq and never reaches a shell.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

network=${1:-}
check_network "$network"
data=$(archive_dir "$network")
[[ -d $data ]] || die "no archive directory at $data"
hardware=$(hardware_id)

# the files are read once, from a copy, so that what is hashed is what was judged
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
args=()
for pair in run.env:archive-run.env:runenv invocations.tsv:archive-invocations.tsv:invocations \
  continuity.tsv:archive-continuity.tsv:continuity scan-summary.json:archive-scan-summary.json:summary; do
  IFS=: read -r name staged var <<<"$pair"
  if [[ -f $data/$name ]]; then
    cp "$data/$name" "$stage/$staged"
    sha=$(sha256sum "$stage/$staged" | cut -d' ' -f1)
    args+=(--arg "${var}_sha" "$sha")
    if [[ $var == summary ]]; then
      jq -e 'type == "object"' "$stage/$staged" >/dev/null 2>&1 || die "summary: scan-summary.json is missing or is not a JSON object"
      args+=(--slurpfile summary "$stage/$staged")
    else
      args+=(--rawfile "$var" "$stage/$staged")
    fi
  else
    [[ $var != summary ]] || die "summary: scan-summary.json is missing or is not a JSON object"
    args+=(--argjson "$var" null --arg "${var}_sha" "")
  fi
done

# shellcheck disable=SC2016  # the jq program is single-quoted on purpose
program='
# whole and fractional seconds of an RFC 3339 UTC time; null when the text is not a time that exists
def secs:
  if type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]+)?Z$") then
    sub("\\.[0-9]+Z$"; "Z") as $whole
    | (try ($whole | fromdateiso8601) catch null) as $w
    | if $w != null and ($w | todateiso8601) == $whole
      then $w + ((capture("\\.(?<f>[0-9]+)Z$") | ("0." + .f | tonumber)) // 0)
      else null end
  else null end;
def integer_of($key):
  [(. // "") | split("\n")[] | select(startswith($key + "="))] as $lines
  | if ($lines | length) == 1 and ($lines[0] | test("^" + $key + "=[0-9]+$")) then $lines[0][($key | length) + 1:] | tonumber else null end;
def refusal($m): {refusal: $m};
def rounded: . * 1000 | round / 1000;

$summary[0] as $s
| ($s.started_utc | secs) as $t0
| ($s.finished_utc | secs) as $t1
| ($runenv | integer_of("scanner_pid")) as $pid
| ($runenv | integer_of("proc_start")) as $ps
| ([($invocations // "") | split("\n")[] | select(. != "")]) as $invlines
| ([($continuity // "") | split("\n")[] | select(. != "")]) as $lines
| ($lines[1:] | map(split("\t"))) as $fields
| ($fields | map(
    if length == 5 and (.[0] | secs) != null and (.[1] | test("^[0-9]+$")) and (.[2] | test("^[0-9]+$")) and (.[3] | test("^[01]$"))
    then {utc: .[0], t: (.[0] | secs), pid: (.[1] | tonumber), ps: (.[2] | tonumber), alive: (.[3] | tonumber)}
    else null end)) as $rows
| ($rows | map(select(. != null))) as $seen
| ($seen | length) as $n
| ([range(1; $n) | $seen[.].t - $seen[. - 1].t]) as $gaps
| ([$seen[] | .alive]) as $alive
| ($alive | index(0)) as $gone
| if $s.reached_tip != true then refusal("summary: the scan did not reach the tip")
  elif $s.invocations != 1 then refusal("summary: invocations is not 1")
  elif $t0 == null then refusal("summary: started_utc is not an RFC 3339 UTC time")
  elif $t1 == null then refusal("summary: finished_utc is not an RFC 3339 UTC time")
  elif $t1 <= $t0 then refusal("summary: finished_utc is not after started_utc")
  elif (($s.seconds | type) != "number") or $s.seconds <= 0 then refusal("summary: seconds is not positive")
  elif (($s.last | type) != "object") or (($s.last.slot | type) != "number") or (($s.last.block_hash | type) != "string")
       or ($s.last.block_hash | test("^[0-9a-f]{64}$") | not) then refusal("summary: last is not a chain point")
  elif $invocations == null then refusal("invocations: invocations.tsv is missing")
  elif ($invlines | length) != 1 then refusal("invocations: invocations.tsv does not hold exactly one line")
  elif ($invlines[0] | split("\t")) as $f | ($f | length) != 2 or $f[1] != "fresh" then refusal("invocations: the launch is not fresh")
  elif $pid == null then refusal("run.env: scanner_pid is missing or is not an integer")
  elif $ps == null then refusal("run.env: proc_start is missing or is not an integer")
  elif $continuity == null then refusal("continuity: continuity.tsv is missing")
  elif $lines[0] != "utc\tpid\tproc_start\talive\tslot" then refusal("continuity: the header is not utc, pid, proc_start, alive, slot")
  elif ($rows | any(. == null)) then refusal("continuity: a row is malformed")
  elif ($seen | any(.pid != $pid or .ps != $ps)) then refusal("continuity: a row names another process")
  elif ($gaps | any(. < 0)) then refusal("continuity: the rows are out of order")
  elif ($alive | any(. == 1) | not) then refusal("continuity: the process is never seen alive")
  elif ($seen[0].t - $t0) < 0 or ($seen[0].t - $t0) > 300 then refusal("continuity: the first row is not within 300 s after started_utc")
  elif $t1 < $seen[0].t then refusal("continuity: finished_utc is before the first row")
  elif ($gaps | any(. > 300)) then refusal("continuity: two rows are more than 300 s apart")
  elif $gone != null and ($alive[$gone:] | any(. == 1)) then refusal("continuity: the process is seen alive after it was seen gone")
  elif ($seen | any(.alive == 1 and .t >= $t1) | not) then refusal("continuity: the process is not seen alive at or after finished_utc")
  else
    {result: {
      recipe: "archive-duration \($network)", network: $network, part: "archive-index", status: "measured",
      chain_point: {slot: $s.last.slot, block_hash: $s.last.block_hash}, hardware: $hardware,
      duration_s: (($t1 - $t0) | rounded), duration_h: ((($t1 - $t0) / 3600) | rounded), duration_resolution_s: 0,
      started_utc: $s.started_utc, finished_utc: $s.finished_utc,
      scanner_pid: $pid, proc_start: $ps,
      observations: {continuity_rows: $n, alive_rows: ($alive | map(select(. == 1)) | length),
                     first_utc: $seen[0].utc, last_utc: $seen[-1].utc, max_gap_s: ($gaps | max // 0)},
      raw: [{file: "archive-run.env", sha256: $runenv_sha}, {file: "archive-invocations.tsv", sha256: $invocations_sha},
            {file: "archive-continuity.tsv", sha256: $continuity_sha}, {file: "archive-scan-summary.json", sha256: $summary_sha}]}}
  end'

verdict=$(jq -n -S --arg network "$network" --arg hardware "$hardware" "${args[@]}" "$program") || die "the record could not be read"
if jq -e 'has("refusal")' <<<"$verdict" >/dev/null; then
  die "$(jq -r '.refusal' <<<"$verdict")"
fi
jq -S '.result' <<<"$verdict" >"$stage/archive-index-sync.json"
publish "$network" "$stage" archive-run.env archive-invocations.tsv archive-continuity.tsv archive-scan-summary.json archive-index-sync.json
