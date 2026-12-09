#!/usr/bin/env bash
# Regenerate the tables of the sizing report from the committed results.
#
# usage: report.sh [--results <dir>] [--page <file>]
#
# Each network has four regions in the page, between the lines
#   <!-- report:begin <name> -->   and   <!-- report:end <name> -->
# where <name> is the network (the table of the parts), or curve, fits or derivations followed by the network.
# Everything between them is replaced; everything else is left alone, so the
# command is idempotent.
#
# Results: <results>/host.json, <results>/pending.json and
# <results>/<network>/<part>-<kind>.json, retained-points-curve.json and fits.json (files under inputs/ are inputs of
# recipes, not results). A value that is an estimate says so in the result (an estimates entry and a derivation) and the
# cell reads "estimate:" and links the derivation. A sync duration whose resolution is 0 was read from the clock of one
# process (archive-duration) and shows no "late" bound. Every result carries a chain point
# (slot and block hash), a hardware reference that host.json defines, a status
# (measured or in-progress) and the recipe that produced it. A result without
# them, or a part without a result and without a pending reason, stops the
# generation and names the file and the field. A measured result that gives no
# figure for a cell may carry pending_reason, the text the cell shows after
# "pending"; it takes the place of the pending reason of the part.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

results=$here/docs/results
page=$here/docs/sizing.md
while [[ $# -gt 0 ]]; do
  case $1 in
    --results) results=$2; shift 2 ;;
    --page) page=$2; shift 2 ;;
    *) echo "report: unknown argument $1" >&2; exit 2 ;;
  esac
done
confine --results "$results" "$here/docs/results"
confine --page "$page" "$here/docs"

networks=(preprod mainnet)

for f in "$results/host.json" "$results/pending.json" "$page"; do
  [[ -s $f ]] || { echo "report: missing or empty $f" >&2; exit 1; }
done
for net in "${networks[@]}"; do
  for name in "$net" "curve $net" "fits $net" "derivations $net"; do
    for kind in begin end; do
      grep -qxF "<!-- report:$kind $name -->" "$page" ||
        { echo "report: $page lacks the line <!-- report:$kind $name -->" >&2; exit 1; }
    done
  done
done

files=()
for net in "${networks[@]}"; do
  [[ -d $results/$net ]] || continue
  while IFS= read -r f; do files+=("$f"); done < <(find "$results/$net" -maxdepth 1 -name "*.json" | sort)
done

# every raw file a result names must still be what the result recorded
raw_errors=()
for f in "${files[@]}"; do
  rel=${f#"$results"/}
  jq -e '(.raw // []) | type == "array"' "$f" >/dev/null 2>&1 || { raw_errors+=("$rel: raw is not a list"); continue; }
  while IFS=$'\t' read -r name sha; do
    if [[ ! $name =~ ^[A-Za-z0-9._-]+$ || $name == . || $name == .. ]]; then
      raw_errors+=("$rel: raw file name $name is not a plain file name")
    elif [[ ! -f $(dirname "$f")/$name ]]; then
      raw_errors+=("$rel: raw file $name is missing")
    elif [[ $(sha256sum "$(dirname "$f")/$name" | cut -d' ' -f1) != "$sha" ]]; then
      raw_errors+=("$rel: raw file $name differs from the recorded sha256")
    fi
  done < <(jq -r '(.raw // [])[] | [(.file // ""), (.sha256 // "")] | @tsv' "$f")
done
if [[ ${#raw_errors[@]} -gt 0 ]]; then
  printf 'report: %s\n' "${raw_errors[@]}" >&2
  exit 1
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# shellcheck disable=SC2016  # the jq program is single-quoted on purpose
program='
def f1: (. * 10 | round) as $n | "\($n / 10 | floor).\($n % 10)";
def bytes:
  if . < 1024 then "\(.) B"
  elif . < 1048576 then "\(. / 1024 | f1) KiB"
  elif . < 1073741824 then "\(. / 1048576 | f1) MiB"
  else "\(. / 1073741824 | f1) GiB" end;
def duration: if . < 3600 then "\(. / 60 | f1) min" else "\(. / 3600 | f1) h" end;
def span: if . < 120 then "\(.) s" else duration end;
# an upper bound is shown rounded up to the tenth, never to the nearest
def c1($unit): (. * 10 / $unit | ceil) as $n | "\($n / 10 | floor).\($n % 10)";
def duration_up: if . < 3600 then "\(c1(60)) min" else "\(c1(3600)) h" end;
def span_up: if . < 120 then "\(.) s" else duration_up end;
def num: type == "number";
def has_hex64: type == "string" and test("^[0-9a-f]{64}$");

def parts: [
  {id: "address-tree", label: "Address tree"},
  {id: "asset-tree", label: "Asset tree"},
  {id: "retained-points", label: "Retained chain points"},
  {id: "archive-index", label: "Archive index"},
  {id: "archive-copy", label: "Archive filtered copy"},
  {id: "lineage-indexes", label: "Lineage indexes"}];

def columns: [
  {id: "sync", label: "Initial sync", kind: "sync"},
  {id: "disk", label: "Disk at tip", kind: "tip"},
  {id: "memory", label: "Memory at tip", kind: "tip"},
  {id: "rollback", label: "Rollback at maximum depth", kind: "rollback"},
  {id: "answer", label: "Answer size", kind: "requests"},
  {id: "proof", label: "Proof size", kind: "requests"},
  {id: "latency", label: "Latency", kind: "requests"}];

def rank($q; $a): $a[(($q * ($a | length)) | ceil) - 1];
# the figures of the request cells, from the field each part measures them in: the address tree from its sample of
# addresses and proofs, the archive index from the fetch of a transaction, the lineage indexes from the readbacks that
# succeeded (nearest rank, seconds shown as milliseconds)
def answer_bytes:
  if .part == "archive-index" then .transaction_bytes.p50
  elif .part == "lineage-indexes" then ([.readbacks.output_bytes[]? | select(num)] | sort | if length > 0 then rank(0.5; .) else null end)
  else .utxos_by_address.answer_bytes.p50 end;
def latency_ms:
  if .part == "archive-index" then {p50: .latency_ms.total.p50, p99: .latency_ms.total.p99}
  elif .part == "lineage-indexes" then ([.readbacks.seconds[]? | select(num) | . * 1000] | sort | if length > 0 then {p50: rank(0.5; .), p99: rank(0.99; .)} else null end)
  else {p50: .proof.latency_ms.p50, p99: .proof.latency_ms.p99} end;

# the text of one cell, from a measured result; null when its field is absent
def value($id):
  if $id == "sync" then
    (if (.duration_s | num) and (.duration_resolution_s | num)
     then (if .duration_resolution_s == 0 then "\(.duration_s | duration)" else "\(.duration_s | duration_up) (up to \(.duration_resolution_s | span_up) late)" end)
     else null end)
  elif $id == "disk" then (if (.db_bytes | num) then .db_bytes | bytes else null end)
  elif $id == "memory" then (if (.rss_kb | num) then .rss_kb * 1024 | bytes else null end)
  elif $id == "rollback" then (if (.rollback_s | num) then .rollback_s | duration else null end)
  elif $id == "answer" then (answer_bytes as $v | if ($v | num) then $v | bytes else null end)
  elif $id == "proof" then (if (.proof.bytes.p50 | num) then .proof.bytes.p50 | bytes else null end)
  elif $id == "latency" then
    (latency_ms as $l | if ($l | type) == "object" and ($l.p50 | num) and ($l.p99 | num)
     then "p50 \($l.p50 | f1) ms, p99 \($l.p99 | f1) ms" else null end)
  else error("no cell named \($id)") end;

def kinds: [columns[].kind] | unique;
def hardware_text($h):
  [ ($h.cpu_model // empty),
    (if ($h.logical_cpus | num) then "\($h.logical_cpus) logical CPUs" else empty end),
    (if ($h.ram_bytes | num) then "\($h.ram_bytes | bytes) RAM" else empty end),
    ([$h.data_volume.type, $h.data_volume.model] | map(select(. != null)) | join(" ") | select(. != "")) ]
  | join(", ");
def escape: gsub("\\|"; "\\|");
def f2: (. * 100 | round) as $n | "\($n / 100 | floor).\(($n % 100) | if . < 10 then "0\(.)" else "\(.)" end)";
def latency: if . < 1 then "\(. * 1000 | f1) ms" elif . < 60 then "\(f1) s" elif . < 3600 then "\(. / 60 | f1) min" else "\(. / 3600 | f1) h" end;
def interval_label: {"every-block": "every block", "every-10-blocks": "every 10 blocks", "every-hour": "every hour", "every-epoch": "every epoch", "none": "none"}[.] // .;
def point_note($fn; $r; $hid; $hw): "[^\($fn)]: slot \($r.chain_point.slot), block \($r.chain_point.block_hash), hardware \($hid) (\(hardware_text($hw)))";

$host[0].hardware as $hw
| ($hw.id) as $hid
| $pend[0] as $pend
| (reduce inputs as $r ({}; .[input_filename | split("/") | .[-2:] | join("/")] = $r)) as $res
| ([ $res | to_entries[] | .key as $f | .value as $r
     | ($f | split("/")) as [$net, $file]
     | (if ($r.recipe | type) != "string" then "\($f): missing recipe" else empty end),
       (if $r.network != $net then "\($f): network is \($r.network), expected \($net)" else empty end),
       (if $file == "fits.json" then "fits" elif $file == "retained-points-curve.json" then "retained-points" else ($file | sub("-(sync|tip|requests|rollback)\\.json$"; "")) end) as $filepart
         | (if $r.part != $filepart then "\($f): part is \($r.part), expected \($filepart)" else empty end),
       (if ($r.estimates | type) == "object" and (($r.derivation | type) != "string" or ($r.derivation | test("^\\s*$"))) then "\($f): an estimate carries no derivation" else empty end),
       (if ($file | endswith("-rollback.json")) and ($r.rollback_s | num) and ((($r.estimates // {}) | has("rollback_s")) | not) then "\($f): rollback_s is an estimate and the result does not label it" else empty end),
       (if (["measured", "in-progress", "tip-moved"] | index($r.status)) == null then "\($f): status must be measured, in-progress or tip-moved" else empty end),
       (if ($r.chain_point.slot | num | not) then "\($f): missing chain_point.slot" else empty end),
       (if ($r.chain_point.block_hash | type) != "string" then "\($f): missing chain_point.block_hash"
        elif ($r.chain_point.block_hash | has_hex64 | not) then "\($f): chain_point.block_hash is not 64 hexadecimal digits"
        else empty end),
       (if $r.status == "tip-moved" then
          (if ($r.chain_point_after.slot | num | not) then "\($f): missing chain_point_after.slot" else empty end),
          (if ($r.chain_point_after.block_hash | has_hex64 | not) then "\($f): missing chain_point_after.block_hash" else empty end)
        else empty end),
       (if ($r.hardware | type) != "string" then "\($f): missing hardware"
        elif $r.hardware != $hid then "\($f): unknown hardware \($r.hardware)"
        else empty end),
       (if ([parts[].id as $p | kinds[] as $k | "\($p)-\($k).json"] + ["fits.json", "retained-points-curve.json"] | index($file)) == null
        then "\($f): not the result of a part and a column kind" else empty end)
   ]) as $invalid
| ([ $pend | to_entries[] | .key as $k | .value as $v
     | (if ($v | type) != "string" or ($v | test("^\\s*$")) then "pending reason for \($k) is empty or not text" else empty end),
       (if ([ $net_list[] as $n | parts[] as $p | ("\($n)/\($p.id)", (columns[] | "\($n)/\($p.id)/\(.id)")) ] + [ $net_list[] as $n | "\($n)/fits" ] | index($k)) == null
        then "pending entry \($k) names no cell" else empty end)
   ]) as $pending_errors
| [ $net_list[] as $net
    | parts[] as $p
    | columns[] as $c
    | "\($net)/\($p.id)/\($c.id)" as $ck
    | (($pend[$ck] // $pend["\($net)/\($p.id)"]) | if type == "string" then . else null end) as $reason
    | $res["\($net)/\($p.id)-\($c.kind).json"] as $r
    | {net: $net, part: $p.id, col: $c.id,
       fn: "\($net)-\($p.id)-\($c.kind)",
       cell:
         (if $r == null then
            (if $reason != null then {text: "pending (\($reason | escape))"}
             else {err: "no result and no pending reason for \($ck)"} end)
          elif $r.status == "in-progress" and $c.id == "sync" then
            {text: "pending (sync not at the tip)"}
          elif $r.status == "in-progress" then
            {text: "pending (sync in progress at slot \($r.processed_slot // $r.chain_point.slot))"}
          elif $r.status == "tip-moved" then
            {text: "pending (tip moved during the sample from slot \($r.chain_point.slot) to slot \($r.chain_point_after.slot))"}
          else
            ($r | value($c.id)) as $v
            | (($r.estimates // {}) | has("rollback_s")) as $est_rollback
            | if $v != null then {text: (if $c.id == "rollback" and $est_rollback then "estimate: \($v) ([derivation](#derivation-\($net)-\($p.id)-\($c.kind))) [^\($net)-\($p.id)-\($c.kind)]" else "\($v) [^\($net)-\($p.id)-\($c.kind)]" end), footnote: "\($net)-\($p.id)-\($c.kind)", point: $r.chain_point, via: $r.chain_point_source}
              elif ($r.pending_reason | type) == "string" and ($r.pending_reason | test("\\S")) then {text: "pending (\($r.pending_reason | escape))"}
              elif $reason != null then {text: "pending (\($reason | escape))"}
              else {err: "field absent and no pending reason for \($ck)"} end
          end)} ] as $cells
| ([ $net_list[] as $net
     | $res["\($net)/retained-points-curve.json"] as $cv
     | select($cv != null)
     | select(($cv.intervals | any(.retained_points == null or .leaves_per_point == null or .storage_bytes_per_day == null or .latency_s["1"] == null or .latency_s["10"] == null or .latency_s["100"] == null)))
     | select(($cv.pending_reason // $pend["\($net)/retained-points"]) == null)
     | "\($net)/retained-points-curve.json: a value is missing and neither the result nor pending.json gives a reason" ]) as $curve_errors
| ($invalid + $pending_errors + $curve_errors + [$cells[] | .cell.err | select(. != null)]) as $errors
| if ($errors | length) > 0 then {errors: $errors}
  else
    {errors: [],
     regions: (([ $net_list[] as $net
       | ([ "| Part | " + ([columns[].label] | join(" | ")) + " |",
            "|" + ([range(0; 8)] | map("---") | join("|")) + "|" ]
          + [ parts[] as $p
              | "| \($p.label) | " + ([ $cells[] | select(.net == $net and .part == $p.id) | .cell.text ] | join(" | ")) + " |" ]) as $table
       | ([ $cells[] | select(.net == $net and .cell.footnote != null) | {fn: .cell.footnote, point: .cell.point, via: .cell.via} ]
          | unique_by(.fn)
          | map("[^\(.fn)]: slot \(.point.slot), block \(.point.block_hash), hardware \($hid) (\(hardware_text($hw)))" + (if .via == "block-listing" then "; the block hash was resolved afterwards from the block listing of the service" else "" end))) as $notes
       | ($res["\($net)/address-tree-sync.json"].phases // []) as $phases
       | (if ($phases | length) > 0 then ["", "| Phase of the address-tree sync | Time |", "|---|---|"] + [$phases[] | "| \(.name) | \(.status // "\(.duration_s) s") |"] else [] end) as $phase_table
       | {key: $net, value: ($table + $phase_table + (if ($notes | length) > 0 then ([""] + ($notes | map(., ""))[:-1]) else [] end) | join("\n"))} ] | from_entries)
       + ([ $net_list[] as $net
            | $res["\($net)/retained-points-curve.json"] as $cv
            | "\($net)-retained-points-curve" as $fn
            | {key: "curve-\($net)",
               value: (if $cv == null then
                         (if $pend["\($net)/retained-points"] != null then "pending (\($pend["\($net)/retained-points"] | escape))" else "pending (no curve and no reason)" end)
                       else
                         ([ "| Sampling interval | Retained points | Changed leaves per retained point | Storage per day | Read latency 1 interval back | 10 intervals back | 100 intervals back |", "|---|---|---|---|---|---|---|" ]
                          + [ $cv.intervals[]
                              | ($cv.pending_reason // $pend["\($net)/retained-points"] // "no value") as $why
                              | "pending (\($why | escape))" as $none
                              | def shown(f): if . == null then $none else f end;
                                "| \(.name | interval_label) | \(.retained_points | shown(tostring)) | \(.leaves_per_point | shown(f2)) | \(.storage_bytes_per_day | shown("estimate: \(bytes) ([derivation](#derivation-\($fn))) [^\($fn)]")) | \(.latency_s["1"] | shown("estimate: \(latency)")) | \(.latency_s["10"] | shown("estimate: \(latency)")) | \(.latency_s["100"] | shown("estimate: \(latency)")) |" ]
                          + [ "", point_note($fn; $cv; $hid; $hw) ]) | join("\n")
                       end)} ] | from_entries)
       + ([ $net_list[] as $net
            | $res["\($net)/fits.json"] as $ft
            | {key: "fits-\($net)",
               value: (if $ft == null then
                         (if $pend["\($net)/fits"] != null then "pending (\($pend["\($net)/fits"] | escape))" else "pending (no fits result and no reason)" end)
                       else
                         ([ "| Configuration | Retention | Disk | Memory | " + ([$ft.targets[].name] | join(" | ")) + " |", "|" + ([range(0; 4 + ($ft.targets | length))] | map("---") | join("|")) + "|" ]
                          + [ $ft.configurations[]
                              | . as $c
                              | "| \($c.components | join(" + ")) | \(if $c.retention.interval == "none" then "none" else "\($c.retention.interval | interval_label), \($c.retention.days) days" end) | \(if $c.disk_bytes != null then ($c.disk_bytes | bytes) elif ($c.disk_missing // []) | length > 0 then "not established: \(($c.disk_missing // []) | join(", ")) not measured" else "pending (\($ft.pending_reason // $pend["\($net)/fits"] // "no value" | escape))" end) | \(if $c.memory_bytes != null then ($c.memory_bytes | bytes) elif ($c.memory_missing // []) | length > 0 then "not established: \(($c.memory_missing // []) | join(", ")) not measured" else "pending (\($ft.pending_reason // $pend["\($net)/fits"] // "no value" | escape))" end) | " + ([$c.verdicts[] | "disk \(.disk); memory \(.memory // "-")"] | join(" | ")) + " |" ])
                         | join("\n")
                       end)} ] | from_entries)
       + ([ $net_list[] as $net
            | [ $res | to_entries[] | select(.key | startswith("\($net)/")) | select((.value.derivation | type) == "string" and (.value.derivation | test("\\S")))
                | (.key | split("/")[1] | sub("\\.json$"; "")) as $base
                | "<h3 id=\"derivation-\($net)-\($base)\">\(if ($base | endswith("-rollback")) then "Rollback at maximum depth" else "Storage and read latency of the retained chain points" end)</h3>\n\n\(.value.derivation)\n" ] as $items
            | {key: "derivations-\($net)", value: (if ($items | length) > 0 then ($items | join("\n")) else "No result of this network carries an estimate." end)} ] | from_entries))}
  end
'

out=$tmp/out.json
jq -n --argjson net_list '["preprod","mainnet"]' \
  --slurpfile host "$results/host.json" --slurpfile pend "$results/pending.json" \
  "$program" "${files[@]}" /dev/null >"$out" ||
  { echo "report: could not read the results under $results" >&2; exit 1; }

if [[ $(jq '.errors | length' "$out") -gt 0 ]]; then
  jq -r '.errors[] | "report: " + .' "$out" >&2
  exit 1
fi

for net in "${networks[@]}"; do
  for key in "$net" "curve-$net" "fits-$net" "derivations-$net"; do
    jq -r --arg k "$key" '.regions[$k]' "$out" >"$tmp/$key.region"
  done
done

awk -v dir="$tmp" '
  /^<!-- report:begin ((curve|fits|derivations) )?(preprod|mainnet) -->$/ {
    key = ($3 == "curve" || $3 == "fits" || $3 == "derivations") ? $3 "-" $4 : $3
    print
    while ((getline line < (dir "/" key ".region")) > 0) print line
    skipping = 1
    next
  }
  /^<!-- report:end ((curve|fits|derivations) )?(preprod|mainnet) -->$/ { skipping = 0 }
  skipping { next }
  { print }
' "$page" >"$tmp/page.new"
cat "$tmp/page.new" >"$page"
