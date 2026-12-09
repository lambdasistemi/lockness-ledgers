#!/usr/bin/env bash
# Which configurations fit on the measuring host and on named smaller machines.
#
# usage: fits.sh <network> <sizes file>
# The sizes file is JSON: {"sizes": [{"name", "cpus", "ram_bytes", "disk_bytes"}, ...]}. Environment: SIZING_ROOT is not
# read; RESULTS_DIR.
#
# Reads the results of <network>: address-tree-tip.json (the size on disk of the database directory of the service, as
# du reports it, and its resident memory), archive-index-tip.json (the size on disk of the archive database directory,
# which holds the index, the filtered copy and the lineage indexes in one database, and the resident memory of whatever
# serves it, when a result gives one), asset-tree-tip.json, and retained-points-curve.json (storage per day for each
# sampling interval). The logical bytes of the columns are never a size on disk and are not used. Every figure in the
# result names its source. A configuration is a set of parts, with or without retained points for a sampling interval and
# a number of days. Its disk and its memory are the sums of what each part occupies; a part that has no figure (a result
# that is missing, or holds no size on disk, or holds no resident memory) gives no total: the configuration has no total
# for it and the verdict reads
# "not established: <parts> not measured". The retained points are stored by the address tree and add no memory of
# their own. The verdict against a machine compares the disk with its disk and the memory with its memory. Two parts
# that name one slot must name one block hash.
# Writes <results>/<network>/fits.json.
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

network=${1:-}
check_network "$network"
sizes=${2:-}
[[ -s $sizes ]] || die "no sizes file at ${sizes:-<none>}"
jq -e '.sizes | type == "array" and length > 0 and all(.[]; (.name | type == "string") and (.ram_bytes | type == "number") and (.disk_bytes | type == "number"))' "$sizes" >/dev/null ||
  die "$sizes holds no size with a name, ram_bytes and disk_bytes"
hardware=$(hardware_id)
dir=$results/$network
[[ -s $dir/address-tree-tip.json ]] || die "no measured address tree at $dir/address-tree-tip.json: nothing to size"
host=$(jq -c '.hardware | {name: "measuring host", cpus: .logical_cpus, ram_bytes: .ram_bytes, disk_bytes: .data_volume.size_bytes}' "$results/host.json")
jq -e '(.ram_bytes | type == "number") and (.disk_bytes | type == "number")' <<<"$host" >/dev/null || die "$results/host.json records no memory and no disk size"

# one object per part: its figures, or that it has none
parts=$(for part in address-tree:address-tree archive-database:archive-index asset-tree:asset-tree; do
  name=${part%%:*}
  file=$dir/${part##*:}-tip.json
  if [[ -s $file ]]; then
    jq -c --arg name "$name" '
      {name: $name, chain_point: .chain_point}
      + (if $name == "archive-database" then
           (if .status == "measured" and (.directory_bytes | type) == "number" then {disk_bytes: .directory_bytes, disk_source: "size on disk of the archive database directory (archive-sizes directory_bytes)"} else {} end)
         else
           (if .status == "measured" and (.db_bytes | type) == "number" then {disk_bytes: .db_bytes, disk_source: "size on disk of the database directory of the service (du -sb, tip-footprint db_bytes)"} else {} end)
         end)
      + (if .status == "measured" and (.rss_kb | type) == "number" then {memory_bytes: (.rss_kb * 1024), memory_source: "resident memory of the process (rss_kb)"} else {} end)' "$file"
  else
    jq -n -c --arg name "$name" '{name: $name}'
  fi
done | jq -s -c .)
curve='null'
[[ ! -s $dir/retained-points-curve.json ]] || curve=$(jq -c '{chain_point, intervals: [.intervals[] | {name, storage_bytes_per_day}]}' "$dir/retained-points-curve.json")

# one block hash per slot across the parts
clash=$(jq -r -n --argjson parts "$parts" --argjson curve "$curve" '
  ([$parts[] | select(.chain_point) | .chain_point] + (if $curve then [$curve.chain_point] else [] end))
  | group_by(.slot) | map(select((map(.block_hash) | unique | length) > 1)) | first // empty
  | "slot \(.[0].slot) is named by two results with different block hashes: \(map(.block_hash) | unique | join(" and "))"')
[[ -z $clash ]] || die "$clash"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
jq -S -n --arg network "$network" --arg hardware "$hardware" --argjson parts "$parts" --argjson curve "$curve" --argjson host "$host" \
  --slurpfile sizes "$sizes" --slurpfile tip "$dir/address-tree-tip.json" '
  def verdict($need; $have; $names): if ($names | length) > 0 then "not established: \($names | join(", ")) not measured"
    elif $need <= $have then "fits" else "exceeds" end;
  ($parts | map({key: .name, value: .}) | from_entries) as $by
  | ([$host] + $sizes[0].sizes) as $targets
  | def build($base; $retention):
      ($base + (if $retention.interval == "none" then [] else ["retained-points"] end)) as $components
      | ($components | map(
           if . == "retained-points" then
             ($curve.intervals | map(select(.name == $retention.interval)) | first | .storage_bytes_per_day) as $d
             | {name: ., disk: (if $d == null then null else $d * $retention.days end), memory: "included"}
           else {name: ., disk: $by[.].disk_bytes, memory: $by[.].memory_bytes} end)) as $cs
      | ([$cs[] | select(.disk == null) | .name]) as $disk_missing
      | ([$cs[] | select(.memory == null) | .name]) as $memory_missing
      | ([$cs[] | .disk // 0] | add) as $disk
      | ([$cs[] | select(.memory != "included") | .memory // 0] | add) as $memory
      | {components: $components, retention: $retention, complete: ($disk_missing | length == 0)}
        + (if ($disk_missing | length) == 0 then {disk_bytes: $disk} else {disk_missing: $disk_missing} end)
        + (if ($memory_missing | length) == 0 then {memory_bytes: $memory} else {memory_missing: $memory_missing} end)
        + {verdicts: [$targets[] | {target: .name,
             disk: verdict($disk; .disk_bytes; $disk_missing), memory: verdict($memory; .ram_bytes; $memory_missing)}]};
  [["address-tree"], ["address-tree", "archive-database"], ["address-tree", "asset-tree"]] as $bases
  | [{interval: "none", days: 0}] as $none
  | [($curve.intervals // [])[] | .name as $i | (7, 30) as $d | {interval: $i, days: $d}] as $retained
  | {recipe: "fits \($network)", network: $network, part: "fits", status: "measured",
     chain_point: $tip[0].chain_point, hardware: $hardware,
     targets: ($targets | map({name, cpus, ram_bytes, disk_bytes})),
     parts: $parts, retained_points: $curve,
     configurations: [$bases[] as $b | ($none + $retained)[] as $r | build($b; $r)]}' >"$stage/fits.json"
publish "$network" "$stage" fits.json
