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
