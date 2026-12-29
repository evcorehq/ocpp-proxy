#!/usr/bin/env bash
# Runs the two CSMSs, the proxy and a station, and acts on them.
# README.md in this directory explains the test.
set -euo pipefail

cd "$(dirname "$0")"

readonly station=CP001
readonly card=AABBCCDD
readonly proxy=http://127.0.0.1:19090
# The commit of tcsms in compose.yaml: the terminal UI must fit its APIs.
readonly tui=github.com/evcorehq/tcsms/cmd/tcsms-tui@49cca40192fa8bd9e66b5759e61f2936cf4fae80

usage() {
  cat <<TEXT
Usage: ./demo.sh COMMAND

  up             Build and start everything, with the station $station
  tui main       Open the terminal UI of the main CSMS (needs Go)
  tui support    Open the terminal UI of the support CSMS (needs Go)
  state          Show who is in control of the station
  charge         Plug the car in and show the card
  unplug         Take the car away
  stop-charge    Let the support CSMS end the charge (RemoteStopTransaction)
  main-down      Stop the main CSMS
  main-up        Start the main CSMS again
  history        Show the charges that each CSMS knows
  messages       Show the last 30 messages, with their sender and receiver
  down           Stop everything and delete the data
TEXT
}

compose() { docker compose --profile station "$@"; }

vevse() { compose exec station vevse "$@"; }

sql() {
  local database="$1" query="$2"
  shift 2
  compose exec -T database psql --username postgres --dbname "${database}" --command "${query}" "$@"
}

# The ports and the token of a CSMS.
csms() {
  case "$1" in
    main) port=18080 token=main-token-for-this-test-only-0001 ;;
    support) port=18180 token=support-token-for-this-test-only-01 ;;
    *) usage >&2 && exit 2 ;;
  esac
}

request() { curl --silent --show-error --fail-with-body --retry 20 --retry-delay 1 --retry-all-errors "$@"; }

# The engine refuses a station that it does not know, and tcsms a card.
register() {
  csms "$1"
  request --output /dev/null --header "Authorization: Bearer ${token}" \
    --data "{\"stationId\":\"${station}\"}" "http://127.0.0.1:${port}/v1/stations"
  request --output /dev/null --request PUT --data '{"status":"Accepted"}' \
    "http://127.0.0.1:$((port + 1))/tokens/${card}"
}

up() {
  compose up --build --detach --wait database queue main-core support-core
  compose up --build --detach main-csms support-csms main-gateway support-gateway proxy
  register main
  register support
  request --output /dev/null "${proxy}/ready"
  if [[ "${1:-}" != --no-station ]]; then
    compose up --detach station
    until vevse version >/dev/null 2>&1; do sleep 1; done
    vevse station start --profile /station.json
  fi
  state
}

state() { request "${proxy}/stations" | jq .; }

charge() {
  vevse evse plug-in --station "${station}" --evse 1
  vevse token present --station "${station}" --evse 1 --id "${card}"
}

# The support CSMS has its own id for the charge that runs.
stop_charge() {
  local id
  id="$(sql support "SELECT transaction_id FROM transaction WHERE stop_request::text = 'null'
    ORDER BY position DESC LIMIT 1" --tuples-only --no-align)"
  if [[ -z "${id}" ]]; then
    echo "The support CSMS knows no charge that runs." >&2
    exit 1
  fi
  curl --silent --show-error --data "{\"transactionId\":${id}}" \
    "http://127.0.0.1:18181/stations/${station}/commands/RemoteStopTransaction"
}

history() {
  local name
  for name in main support; do
    echo "The charges in the ${name} CSMS:"
    sql "${name}" "SELECT transaction_id, start_request->>'timestamp' AS started,
      start_request->>'meterStart' AS meter_start, stop_request->>'timestamp' AS stopped,
      stop_request->>'meterStop' AS meter_stop, stop_request->>'reason' AS reason
      FROM transaction ORDER BY position"
  done
  echo "Messages that wait for the main CSMS, or that it refused:"
  request "${proxy}/not-reconciled" | jq .
}

messages() {
  sql proxy "SELECT * FROM (
      SELECT recorded_at::time(3) AS time, sender, receiver, left(frame, 100) AS message
      FROM ocpp_proxy_messages ORDER BY recorded_at DESC, sequence DESC LIMIT 30
    ) AS newest ORDER BY time"
}

case "${1:-}" in
  up) up "${2:-}" ;;
  tui)
    csms "${2:-}"
    OCPP_ENGINE_API_ADDRESS="localhost:${port}" OCPP_ENGINE_API_TOKEN="${token}" \
      OCPP_OPERATOR_API_ADDRESS="localhost:$((port + 1))" go run "${tui}"
    ;;
  state) state ;;
  charge) charge ;;
  unplug) vevse evse unplug --station "${station}" --evse 1 ;;
  stop-charge) stop_charge ;;
  main-down) compose stop --timeout 1 main-gateway main-csms main-core ;;
  main-up) compose up --detach main-core main-csms main-gateway ;;
  history) history ;;
  messages) messages ;;
  down) compose down --volumes --remove-orphans ;;
  *) usage && [[ -z "${1:-}" || "${1}" == help ]] ;;
esac
