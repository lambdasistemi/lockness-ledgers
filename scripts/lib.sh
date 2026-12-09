#!/usr/bin/env bash
# Shared by the recipes. Sourced, never run.
#
# Environment: ARCHIVE_DIR (default archive, a plain name: the archive directory under
# <SIZING_ROOT>/<network>/), SIZING_ROOT (default /srv/prod-hot/lockness-sizing, where the
# runs keep their data), RESULTS_DIR (default docs/results, where results are
# written), CARDANO_ROOT (default /srv/prod-hot/cardano, read only), API_URL
# (default: the API port of the run's recorded launch on the loopback address).
#
# A path override is honoured only inside the allowed root of its kind: the
# results directory of this repository, /srv/prod-hot/lockness-sizing and
# /srv/prod-hot/cardano. Anything else is refused before a file is written,
# unless LOCKNESS_FIXTURES=1 declares that the run is a test on stand-in data.
#
# Assumption: the recipes create their own result and data directories (mkdir -p).
# A directory that already exists as a symlink to somewhere else is not defended
# against; the confinement above is of the paths the caller can name.

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
recipe=$(basename "$0" .sh)

die() {
  echo "$recipe: $*" >&2
  exit 1
}

# confine <what> <path> <allowed root>
confine() {
  local resolved
  [[ ${LOCKNESS_FIXTURES:-} == 1 ]] && return 0
  resolved=$(realpath -m -- "$2")
  [[ $resolved == "$3" || $resolved == "$3"/* ]] || die "$1 $2 is outside the allowed $3"
}

confine_defaults() {
  [[ -z ${RESULTS_DIR:-} ]] || confine RESULTS_DIR "$RESULTS_DIR" "$here/docs/results"
  [[ -z ${SIZING_ROOT:-} ]] || confine SIZING_ROOT "$SIZING_ROOT" /srv/prod-hot/lockness-sizing
  [[ -z ${CARDANO_ROOT:-} ]] || confine CARDANO_ROOT "$CARDANO_ROOT" /srv/prod-hot/cardano
}
confine_defaults

results=${RESULTS_DIR:-$here/docs/results}
root=${SIZING_ROOT:-/srv/prod-hot/lockness-sizing}

# the network is restricted before it enters any path
check_network() {
  case ${1:-} in
    mainnet | preprod | preview) ;;
    *) echo "$recipe: unknown network '${1:-}' (mainnet, preprod or preview)" >&2; exit 2 ;;
  esac
}

# the identifier of the machine, as host.json records it
hardware_id() {
  jq -er '.hardware.id' "$results/host.json" 2>/dev/null ||
    die "no hardware record at $results/host.json (run host-facts first)"
}

api_url() {
  local run_env=$root/$1/run.env port
  if [[ -n ${API_URL:-} ]]; then
    echo "$API_URL"
    return
  fi
  [[ -s $run_env ]] || die "no run recorded at $run_env"
  port=$(sed -n 's/.* -p 127\.0\.0\.1:\([0-9]*\):8080 .*/\1/p; s/.* --api-port \([0-9]*\) .*/\1/p' "$run_env" | head -n 1)
  [[ -n $port ]] || die "no API port in $run_env"
  echo "http://127.0.0.1:$port"
}

# the body of a GET that must answer 200 and complete
api_json() {
  local url=$1 body status rc=0
  body=$(mktemp)
  status=$(curl -s -m 30 -o "$body" -w '%{http_code}' "$url") || rc=$?
  if [[ $rc -ne 0 || $status != 200 ]]; then
    rm -f "$body"
    die "GET $url answered $status (curl exit $rc)"
  fi
  cat "$body"
  rm -f "$body"
}

# the block the service last processed, as JSON {slot, block_hash}
service_point() {
  local api=$1
  api_json "$api/metrics" |
    jq -ce '.lastBlockPoint | capture("^(?<block_hash>[0-9a-f]{64})@(?<slot>[0-9]+)$") | .slot |= tonumber' ||
    die "$api/metrics carries no lastBlockPoint of the form <block hash>@<slot>"
}

# publish <network> <staged dir> <file>...
# Replace the named files of the result directory with the staged ones. Every
# staged file is checked first (present, and valid JSON for *.json) and copied
# beside its destination under a name no other run uses; only then are they
# renamed into place in the order given, so a failure earlier leaves every old
# file as it was. An interruption between renames can leave new raw files beside
# an old result (or the reverse); the result records the hash of each raw file it
# names, so the report refuses that mixture whatever the order.
publish() {
  local net=$1 stage=$2 dir f tmp=$$
  shift 2
  dir=$results/$net
  mkdir -p "$dir"
  for f in "$@"; do
    [[ -s $stage/$f ]] || die "staged $f is missing or empty"
    case $f in
      *.json) jq -e . "$stage/$f" >/dev/null || die "staged $f is not valid JSON" ;;
    esac
  done
  for f in "$@"; do
    cp "$stage/$f" "$dir/.$f.$tmp" || { rm -f "$dir"/.*."$tmp"; die "could not stage $f"; }
  done
  for f in "$@"; do
    mv -f "$dir/.$f.$tmp" "$dir/$f"
    echo "$recipe: wrote $dir/$f" >&2
  done
}

# the directory of the archive of a network: <root>/<network>/<ARCHIVE_DIR>, a plain name (default archive)
archive_dir() {
  local name=${ARCHIVE_DIR:-archive}
  [[ $name =~ ^[a-z][a-z0-9-]*$ ]] || die "ARCHIVE_DIR $name is not a plain lowercase directory name"
  echo "$root/$1/$name"
}

# agree_stream <change stream copy> <block statistics copy> <work directory>
# The blocks a recipe may use are those on which the change stream and the block statistics agree: the same block hash,
# and the same number of outputs created and spent. A line left half written at the end of the stream is dropped; the last
# block, which a scan still writing can leave torn, is cut back when its counts differ; any other block that differs
# refuses the recipe naming its slot. Sets agree_input (the stream to read), agree_trimmed (0 or 1 block cut),
# agree_torn (1 when a half-written line was dropped) and agree_window (slot, hash, created, spent of every block of
# the statistics from the first block of the stream on).
# shellcheck disable=SC2034  # the results are read by the recipe that sources this file
agree_stream() {
  local stream=$1 stats=$2 dir=$3 first check cut_line
  first=$(awk -F'\t' '$1 == "B" { print $2; exit }' "$stream")
  [[ $first =~ ^[0-9]+$ ]] || die "the change stream holds no block"
  agree_window=$dir/window-hashes.tsv
  awk -F'\t' -v from="$first" -v out="$agree_window" '$1 + 0 >= from { print $1 "\t" $2 "\t" $4 "\t" $6 > out }' "$stats"
  [[ -s $agree_window ]] || die "the block statistics hold no block from slot $first on"
  agree_torn=0
  if [[ -n $(tail -c 1 "$stream") ]]; then
    sed -i '$ d' "$stream"
    agree_torn=1
  fi
  check=$(awk -F'\t' -v hashes="$agree_window" '
    function finish() {
      if (idx == 0) return
      if (!(slot in hash)) { bad[idx] = slot; why[idx] = "has no block in the block statistics"; badline[idx] = bline }
      else if (hash[slot] != bhash) { bad[idx] = slot; why[idx] = "is named by two sources with different block hashes: the change stream " bhash ", the block statistics " hash[slot]; badline[idx] = bline }
      else if (c != cr[slot] || s != sp[slot]) { bad[idx] = slot; why[idx] = "is counted differently by the change stream and the block statistics (outputs created or spent)"; badline[idx] = bline }
    }
    BEGIN { while ((getline line < hashes) > 0) { split(line, f, "\t"); hash[f[1] + 0] = f[2]; cr[f[1] + 0] = f[3] + 0; sp[f[1] + 0] = f[4] + 0 } }
    $1 == "B" { finish(); idx++; slot = $2 + 0; bhash = $3; bline = NR; c = 0; s = 0; next }
    $1 == "C" { c++; next }
    $1 == "S" { s++ }
    END {
      finish()
      for (i in bad) if (i + 0 < idx) { print "ERR\tslot " bad[i] " " why[i]; exit 4 }
      if (idx in bad) print "TRIM\t" badline[idx]; else print "OK"
    }' "$stream") || die "$(awk -F'\t' '$1 == "ERR" { print $2 }' <<<"$check")"
  agree_trimmed=0
  agree_input=$stream
  if [[ $check == TRIM* ]]; then
    cut_line=${check#TRIM$'\t'}
    head -n "$((cut_line - 1))" "$stream" >"$dir/change-stream.cut"
    agree_input=$dir/change-stream.cut
    agree_trimmed=1
  fi
  grep -q '^B	' "$agree_input" || die "nothing is left of the change stream after the last block was cut"
}
