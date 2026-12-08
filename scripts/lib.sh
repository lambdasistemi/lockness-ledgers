#!/usr/bin/env bash
# Shared by the result recipes. Sourced, never run.
#
# Environment: SIZING_ROOT (default /srv/prod-hot/lockness-sizing, where the
# runs keep their data), RESULTS_DIR (default docs/results, where results are
# written), API_URL (default: the API port of the run's recorded launch on the
# loopback address).

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
results=${RESULTS_DIR:-$here/docs/results}
root=${SIZING_ROOT:-/srv/prod-hot/lockness-sizing}
recipe=$(basename "$0" .sh)

die() {
  echo "$recipe: $*" >&2
  exit 1
}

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

# GET <url> <body file>: prints the HTTP status; 000 when nothing answered
http_status() {
  curl -s -m 30 -o "$2" -w '%{http_code}' "$1" || true
}

# the body of a GET that must answer 200
api_json() {
  local url=$1 body status
  body=$(mktemp)
  status=$(http_status "$url" "$body")
  if [[ $status != 200 ]]; then
    rm -f "$body"
    die "GET $url answered $status"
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

# write a result atomically: <network> <file name> <json>
write_result() {
  local dir=$results/$1
  mkdir -p "$dir"
  printf '%s\n' "$3" | jq -S . >"$dir/$2.new"
  mv "$dir/$2.new" "$dir/$2"
  echo "$recipe: wrote $dir/$2" >&2
}
