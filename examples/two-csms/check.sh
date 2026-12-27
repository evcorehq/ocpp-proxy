#!/usr/bin/env bash
# The end-to-end test: a station of EVerest charges through the proxy while the
# main CSMS is away. Afterwards the main CSMS must know every charge.
set -euo pipefail

cd "$(dirname "$0")"

finish() {
  local status=$?
  if ((status != 0)); then
    ./demo.sh messages || true
    ./demo.sh history || true
    docker compose --profile station logs --tail 50 || true
  fi
  ./demo.sh down >/dev/null 2>&1 || true
  exit "${status}"
}
trap finish EXIT

# until_true DESCRIPTION COMMAND...: tries for 90 seconds.
until_true() {
  local description="$1" end=$((SECONDS + 90))
  shift
  until "$@"; do
    if ((SECONDS > end)); then
      echo "FAILED: ${description}" >&2
      return 1
    fi
    sleep 1
  done
  echo "ok: ${description}"
}

count() {
  local database="$1" query="$2"
  docker compose exec -T database psql --username postgres --dbname "${database}" \
    --tuples-only --no-align --command "SELECT count(*) FROM ${query}"
}

in_control() { [[ "$(./demo.sh state | jq -r '.stations[0].control')" == "$1" ]]; }
# The last state that the station reported about its connector.
connector_is() {
  local last
  last="$(docker compose exec -T database psql --username postgres --dbname proxy --tuples-only --no-align \
    --command "SELECT frame FROM ocpp_proxy_messages WHERE sender = 'station'
      AND action = 'StatusNotification' AND frame LIKE '%\"connectorId\":1,%'
      ORDER BY recorded_at DESC, sequence DESC LIMIT 1" 2>/dev/null)"
  [[ "${last}" == *"\"$1\""* ]]
}
charging() { (($(count "$1" "transaction WHERE stop_request::text = 'null'") == $2)); }
ended() { (($(count "$1" "transaction WHERE stop_request::text <> 'null'") == $2)); }

./demo.sh up
until_true "the station is ready" connector_is Available

./demo.sh charge
until_true "the main CSMS knows the charge" charging main 1
until_true "the support CSMS knows the charge" charging support 1

./demo.sh main-down
until_true "the support CSMS is in control" in_control support
./demo.sh stop-charge
until_true "the support CSMS ended the charge" ended support 1
./demo.sh unplug
until_true "the station is ready again" connector_is Available

./demo.sh charge
until_true "a new charge starts without the main CSMS" charging support 1
./demo.sh unplug
until_true "the new charge ends" ended support 2

./demo.sh main-up
until_true "the main CSMS knows both charges" ended main 2
until_true "the main CSMS is in control again" in_control main
./demo.sh history
