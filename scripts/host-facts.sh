#!/usr/bin/env bash
# Record the hardware every measurement of this report runs on.
#
# usage: host-facts.sh
# Environment: RESULTS_DIR (default docs/results), DATA_VOLUME (default
# /srv/prod-hot, the volume the databases live on), HOST_ID (default
# sizing-host, the name results use to refer to this machine).
#
# Writes <results>/host.json. The data volume is resolved down to its physical
# disks through the device-mapper and software-RAID layers, so the recorded
# model and type are those of the disks that hold the data.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
results=${RESULTS_DIR:-$here/docs/results}
volume=${DATA_VOLUME:-/srv/prod-hot}
id=${HOST_ID:-sizing-host}

# the physical disks behind a block device name, one per line
physical_disks() {
  local name=$1 member
  if [[ -d /sys/class/block/$name/slaves && -n $(ls "/sys/class/block/$name/slaves") ]]; then
    for member in /sys/class/block/"$name"/slaves/*; do
      physical_disks "$(basename "$member")"
    done
  elif [[ -e /sys/class/block/$name/partition ]]; then
    basename "$(dirname "$(readlink -f "/sys/class/block/$name")")"
  else
    echo "$name"
  fi
}

[[ -d $volume ]] || { echo "host-facts: $volume is not a directory" >&2; exit 1; }

read -r source fstype size_kb < <(df -k --output=source,fstype,size "$volume" | tail -n 1)
top=$(basename "$(readlink -f "$source")")
mapfile -t disks < <(physical_disks "$top" | sort -u)
[[ ${#disks[@]} -gt 0 ]] || { echo "host-facts: no physical disk found behind $source" >&2; exit 1; }

disk_model() { tr -s ' ' <"/sys/block/$1/device/model" | sed 's/ *$//'; }
first=${disks[0]}
model=$(disk_model "$first")
for d in "${disks[@]}"; do
  [[ $(disk_model "$d") == "$model" ]] || { echo "host-facts: the disks behind $volume are not one model" >&2; exit 1; }
done
if [[ $first == nvme* ]]; then
  type=nvme
elif [[ $(cat "/sys/block/$first/queue/rotational") == 0 ]]; then
  type=ssd
else
  type=hdd
fi

cpu_model=$(awk -F': ' '/^model name/ { print $2; exit }' /proc/cpuinfo)
ram_kb=$(awk '/^MemTotal/ { print $2 }' /proc/meminfo)

mkdir -p "$results"
jq -n \
  --arg id "$id" --arg cpu "$cpu_model" --argjson cpus "$(nproc --all)" \
  --argjson ram "$((ram_kb * 1024))" --arg kernel "$(uname -r)" \
  --arg path "$volume" --arg fstype "$fstype" --argjson size "$((size_kb * 1024))" \
  --arg type "$type" --arg model "$model" --argjson disks "${#disks[@]}" \
  --arg utc "$(date -u +%FT%TZ)" '
  {recipe: "host-facts",
   recorded_utc: $utc,
   hardware: {
     id: $id, cpu_model: $cpu, logical_cpus: $cpus, ram_bytes: $ram, kernel: $kernel,
     data_volume: {path: $path, filesystem: $fstype, size_bytes: $size,
                   type: $type, model: $model, physical_disks: $disks}}}' >"$results/host.json.new"
mv "$results/host.json.new" "$results/host.json"
cat "$results/host.json"
