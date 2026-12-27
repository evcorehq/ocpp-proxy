# ocpp-proxy

[![CI](https://github.com/evcorehq/ocpp-proxy/actions/workflows/ci.yml/badge.svg)](https://github.com/evcorehq/ocpp-proxy/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

`ocpp-proxy` stands between charging stations and their CSMS. It lets one
station work with several CSMSs and other platforms at the same time.

> **Status:** in development. This version relays the messages between the
> stations and one CSMS. [docs/design.md](docs/design.md) says what the proxy
> will do, and [docs/plans/release-1.md](docs/plans/release-1.md) says what
> comes first.

The proxy is optional and works in front of any CSMS that speaks OCPP-J 1.6,
2.0.1 or 2.1.

## Functionalities

- [x] Simple bridge between a central station and the CSMS
- [ ] Enable communication from ONE-CSMS <=> ONE-CS connection, to
  N-CSMS <=> 1-CS
- [ ] Aggregate information in both directions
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
- When one side closes, the proxy closes the other side with the same code.
- A newer connection of a station replaces the older one, but only after the
  CSMS accepts it.

## Settings

The proxy reads environment variables. It checks all of them at start. With a
wrong value it prints every problem and exits with code 2.

| Variable | Default | Purpose |
| --- | --- | --- |
| `OCPP_PROXY_MAIN_URL` | Required | The OCPP-J endpoint of the main CSMS, `ws://` or `wss://`. The proxy adds the identity of the station to its path |
| `OCPP_PROXY_DATABASE_URL` | Required | The PostgreSQL database, `postgres://USER:PASSWORD@HOST:PORT/DATABASE`. Add `?sslmode=verify-full` for TLS |
| `OCPP_PROXY_LISTEN_ADDRESS` | `:9000` | Where the stations connect, `IP:PORT` or `:PORT` |
| `OCPP_PROXY_ADMIN_ADDRESS` | `127.0.0.1:9090` | Where health and metrics are served |
| `OCPP_PROXY_TLS_CERT_FILE`, `OCPP_PROXY_TLS_KEY_FILE` | None | The certificate and key for the stations (PEM). Set both, or neither |
| `OCPP_PROXY_MAIN_CA_FILE` | The CAs of the system | The CAs that sign the certificate of the main CSMS (PEM) |
| `OCPP_PROXY_LOG_RETENTION_DAYS` | `90` | How many days the message log keeps a message |
| `OCPP_PROXY_LOG_LEVEL` | `info` | `debug`, `info`, `warning` or `error` |

## The message log

The table `ocpp_proxy_messages` holds one row for each message: who sent it,
who received it, when, and its text. The proxy creates the table when it
starts.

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
  up to 50,000 messages wait in memory. The proxy drops the messages above
  that and counts them.

## Health and metrics

The admin address serves three pages:

| Page | Answer |
| --- | --- |
| `/health` | 200 while the program runs |
| `/ready` | 200 while the database answers too, 503 otherwise |
| `/metrics` | Metrics in the Prometheus format |

| Metric | Labels | Meaning |
| --- | --- | --- |
| `ocpp_proxy_stations` | | Stations connected now |
| `ocpp_proxy_messages_total` | `sender`, `type`, `action` | Messages by sender |
| `ocpp_proxy_csms_connections_total` | `csms`, `event` | Connections to a CSMS that opened, closed or failed |
| `ocpp_proxy_log_waiting` | | Messages that wait for the database |
| `ocpp_proxy_log_dropped` | | Messages that the log lost since the start |

No metric names a station.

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
