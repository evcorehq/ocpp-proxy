# ocpp-proxy

[![CI](https://github.com/evcorehq/ocpp-proxy/actions/workflows/ci.yml/badge.svg)](https://github.com/evcorehq/ocpp-proxy/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

`ocpp-proxy` stands between charging stations and their CSMS. It lets one
station work with several CSMSs and other platforms at the same time.

> **Status:** first release, not used in production yet.
> [docs/design.md](docs/design.md) says what the proxy does and why. It runs on
> one node and supports the security profiles 1 and 2. The HTTP API for other
> platforms and the change of control by hand are not there yet.

The proxy is optional and works in front of any CSMS that speaks OCPP-J 1.6,
2.0.1 or 2.1.

## Try it

[examples/two-csms](examples/two-csms/README.md) starts a simulated station, the
proxy and two complete CSMSs with Docker. You can stop the main CSMS during a
charge and see what happens.

## Functionalities

- [x] Simple bridge between a central station and the CSMS
- [x] Enable communication from ONE-CSMS <=> ONE-CS connection, to
  N-CSMS <=> 1-CS
- [x] Aggregate information in both directions
- [ ] JSON version conversion
- [ ] WS version conversion
- [ ] JSON to WS conversion
- [ ] JSON versions to WS conversion

The design covers the first three. The conversions have no design yet.

## How it behaves

- The station connects to `ws://PROXY:9000/<identity>`, with any path before
  the identity. The proxy connects to the CSMS with the same identity, login
  and subprotocols, and accepts the station only after the CSMS did.
- When the CSMS refuses the station, the station gets the same HTTP status.
  When the CSMS cannot be reached, the station gets 503.
- Messages pass byte for byte. A message above 1 MiB closes the connection
  with 1009, and a binary message with 1003.
- When the station closes, the proxy closes the connections to every system.
- When the main CSMS is lost, the proxy keeps the station and takes over, see
  [below](#when-the-main-csms-is-down). With `OCPP_PROXY_TAKEOVER=off` it
  closes the station with the same code.
- A newer connection of a station replaces the older one, but only after the
  CSMS accepts it.

## Several systems

`OCPP_PROXY_SYSTEMS_FILE` names a JSON file with the other systems. Each one
speaks OCPP-J, as a CSMS does:

```json
{
  "systems": [
    {
      "name": "support",
      "url": "wss://support.example.com/ocpp",
      "commands": ["RemoteStopTransaction", "UnlockConnector", "Reset"],
      "takeover": true
    }
  ]
}
```

| Field | Default | Purpose |
| --- | --- | --- |
| `name` | Required | The name in the log and the metrics: a-z, 0-9 and `-` |
| `url` | Required | The OCPP-J endpoint, as for the main CSMS |
| `commands` | `[]` | The OCPP requests that the system may send to a station, or `"all"`. An empty list means that it only watches |
| `takeover` | `false` | Whether the system answers the station while the main CSMS is down. The first healthy one in the file takes over |
| `password` | None | The Basic Auth password towards this system. The proxy never gives it the password of the station |
| `caFile` | The CAs of the system | The CAs that sign the certificate of this system (PEM) |

- Every system gets a copy of each request of the station. Only the system in
  control gets the card checks and the certificate requests. The station gets
  only the answer of the system in control.
- A request that is not on the list gets a `SecurityError`.
- The station works on one command at a time. Those of the main CSMS go first.
  A command that waits longer than 30 seconds is dropped.
- In OCPP 1.6 each CSMS gives a transaction its own id. The station gets the id
  of the main CSMS, and the proxy puts the right id in each message.

## When the main CSMS is down

The proxy checks each connection every 10 seconds. The main CSMS counts as down
after 3 checks in a row without a connection or without an answer in 5 seconds.

1. The first healthy system with `"takeover": true` answers the station. Without
   one, the proxy answers by itself.
2. The proxy stores the transaction messages and the security events for the
   main CSMS in PostgreSQL, before the station gets its answer.
3. When the main CSMS is back, it gets the stored messages in their order.
4. When it took all of them and stayed healthy for 5 minutes, it is in control
   again.

| During the outage, without a standby | Works? |
| --- | --- |
| Commands of the other systems, ending a charge | Yes |
| New charge with a card that the main CSMS accepted in the last 24 hours | Yes |
| New charge with an unknown card | No. `OCPP_PROXY_OUTAGE_CARDS` changes this |
| A station that connects, and that the main CSMS accepted before with the same login | Yes |
| Any other station | No, it gets 503 or 401 |

- When the main CSMS refuses a stored message three times, the proxy keeps it
  and lists it under `/not-reconciled`.
- The stored messages of a station go out while that station is connected.
- When PostgreSQL is down too, the proxy closes the station, so that the station
  keeps its messages itself.

## Settings

The proxy reads environment variables. It checks all of them at start. With a
wrong value it prints every problem and exits with code 2.

| Variable | Default | Purpose |
| --- | --- | --- |
| `OCPP_PROXY_MAIN_URL` | Required | The OCPP-J endpoint of the main CSMS, `ws://` or `wss://`. The proxy adds the identity of the station to its path |
| `OCPP_PROXY_DATABASE_URL` | Required | The database, on PostgreSQL 16 or later: `postgres://USER:PASSWORD@HOST:PORT/DATABASE`. Add `?sslmode=verify-full` for TLS |
| `OCPP_PROXY_LISTEN_ADDRESS` | `:9000` | Where the stations connect, `IP:PORT` or `:PORT` |
| `OCPP_PROXY_ADMIN_ADDRESS` | `127.0.0.1:9090` | Where health, metrics and the state are served. It has no login, so keep it private |
| `OCPP_PROXY_TLS_CERT_FILE`, `OCPP_PROXY_TLS_KEY_FILE` | None | The certificate and key for the stations (PEM). Set both, or neither |
| `OCPP_PROXY_MAIN_CA_FILE` | The CAs of the system | The CAs that sign the certificate of the main CSMS (PEM) |
| `OCPP_PROXY_SYSTEMS_FILE` | None | The JSON file with the [other systems](#several-systems) |
| `OCPP_PROXY_TAKEOVER` | `on` | `off` closes the station when the main CSMS is lost |
| `OCPP_PROXY_CHECK_INTERVAL` | `10` | Seconds between two health checks |
| `OCPP_PROXY_CHECK_WAIT` | `5` | Seconds that a system has for an answer |
| `OCPP_PROXY_CHECK_FAILURES` | `3` | Failed checks in a row before a system counts as down |
| `OCPP_PROXY_HEALTHY_TIME` | `300` | Seconds that the main CSMS must be healthy before it gets control back |
| `OCPP_PROXY_OUTAGE_CARDS` | `remembered` | Which cards the proxy accepts by itself: `remembered`, `accept` for every card, or `refuse` for none |
| `OCPP_PROXY_CARD_HOURS` | `24` | Hours that the proxy remembers a card |
| `OCPP_PROXY_LOG_RETENTION_DAYS` | `90` | How many days the message log keeps a message |
| `OCPP_PROXY_LOG_LEVEL` | `info` | `debug`, `info`, `warning` or `error` |

## The message log

The table `ocpp_proxy_messages` holds one row for each message: who sent it,
who received it, when, and its text. The names are `station`, `main`, the names
of the other systems, and `proxy` for a message that the proxy answered or kept
back. The proxy creates its tables when it starts.

```sql
SELECT recorded_at, sender, receiver, frame
FROM ocpp_proxy_messages
WHERE station_identity = 'CP001'
ORDER BY recorded_at DESC, sequence DESC
LIMIT 20;
```

- Passwords appear as `***`. The messages can hold the card ids of drivers, so
  set `OCPP_PROXY_LOG_RETENTION_DAYS` to the time that you need.
- The log is a copy. When PostgreSQL is slow or down, the relay continues and
  up to 50,000 messages (256 MB) wait in memory. The proxy drops the messages
  above that and counts them.

## Health and metrics

The admin address serves these pages:

| Page | Answer |
| --- | --- |
| `/health` | 200 while the program runs |
| `/ready` | 200 while the database answers too, 503 otherwise |
| `/metrics` | Metrics in the Prometheus format |
| `/stations` | The connected stations, their systems and who is in control (JSON) |
| `/not-reconciled` | How many messages wait for the main CSMS, and the last 100 that it refused (JSON) |

| Metric | Labels | Meaning |
| --- | --- | --- |
| `ocpp_proxy_stations` | | Stations connected now |
| `ocpp_proxy_messages_total` | `sender`, `type`, `action` | Messages by sender |
| `ocpp_proxy_csms_connections_total` | `csms`, `event` | Connections to a CSMS that opened, closed or failed |
| `ocpp_proxy_answer_seconds` | `csms`, `action` | How long a CSMS takes to answer a station |
| `ocpp_proxy_control_changes_total` | `to` | How often a system took control of a station |
| `ocpp_proxy_log_waiting` | | Messages that wait for the database |
| `ocpp_proxy_log_dropped` | | Messages that the log lost since the start |

No metric names a station.

## Container

```sh
docker run --publish 9000:9000 --publish 127.0.0.1:9090:9090 \
  --env OCPP_PROXY_MAIN_URL=wss://csms.example.com/ocpp \
  --env OCPP_PROXY_DATABASE_URL=postgres://proxy:secret@db.example.com/proxy \
  --env OCPP_PROXY_ADMIN_ADDRESS=:9090 \
  ghcr.io/evcorehq/ocpp-proxy:0.1.1
```

The program runs as the user 65532, writes no files and needs no volume. Mount
the certificates and the systems file read-only, and give their paths in the
settings. The admin address has no login: publish its port only on a private
address.

## Load

Measured on one machine with 4 cores and 16 GB, which also ran the stations, the
CSMS and PostgreSQL. Each station sent a `MeterValues` every 10 seconds, and the
message log was on.

| Stations | Answer, median | Answer, 99% | Memory of the proxy |
| --- | --- | --- | --- |
| 1,000 | 0.7 ms | 1.9 ms | 259 MB |
| 5,000 | 0.6 ms | 4.5 ms | 510 MB |
| 9,500 | 0.7 ms | 3.3 ms | 696 MB |
| 9,500, without the proxy | 0.3 ms | 0.6 ms | |

The proxy opens one connection to the station and one to each system. Allow it
that many open files, plus 1,000 (`ulimit -n`, or `--ulimit nofile=` in Docker).
The test stopped at 9,500 stations, because that machine allows 20,000 files.
`bench/load.exs` repeats the test.

## Conformance

The [Octane](https://github.com/evcorehq/octane) stories for OCPP 1.6 and 2.0.1
give the same results against the EVCore engine directly and through the proxy,
story by story.

## Build

You need Elixir 1.20 and Erlang/OTP 29. `.tool-versions` has the exact
versions.

```sh
make setup
make check
```

## Dependencies

| Package | Why |
| --- | --- |
| [bandit](https://hex.pm/packages/bandit), [plug](https://hex.pm/packages/plug), [websock_adapter](https://hex.pm/packages/websock_adapter) | The WebSocket and HTTP server |
| [mint_web_socket](https://hex.pm/packages/mint_web_socket) | The WebSocket client towards a CSMS |
| [telemetry](https://hex.pm/packages/telemetry), [telemetry_metrics](https://hex.pm/packages/telemetry_metrics), [telemetry_metrics_prometheus_core](https://hex.pm/packages/telemetry_metrics_prometheus_core) | Metrics |
| [ecto_sql](https://hex.pm/packages/ecto_sql), [postgrex](https://hex.pm/packages/postgrex) | PostgreSQL |

## Documentation

- [docs/design.md](docs/design.md): what the proxy does and why.
- [docs/testing.md](docs/testing.md): the testing policy.
- [AGENTS.md](AGENTS.md): commands and rules for people and coding agents who
  change this repository.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). By opening a pull request you accept
the [Contributor License Agreement](CLA.md).

## License

[MIT](LICENSE), copyright Alexis Sánchez.
