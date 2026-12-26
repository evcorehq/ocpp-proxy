# ocpp-proxy

[![CI](https://github.com/evcorehq/ocpp-proxy/actions/workflows/ci.yml/badge.svg)](https://github.com/evcorehq/ocpp-proxy/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

`ocpp-proxy` stands between charging stations and their CSMS. It lets one
station work with several CSMSs and other platforms at the same time.

> **Status:** in development. This version reads its settings and does not
> relay messages yet. [docs/design.md](docs/design.md) says what the proxy
> will do, and [docs/plans/release-1.md](docs/plans/release-1.md) says what
> comes first.

The proxy is optional and works in front of any CSMS that speaks OCPP-J 1.6,
2.0.1 or 2.1.

## Functionalities

- [ ] Simple bridge between a central station and the CSMS
- [ ] Enable communication from ONE-CSMS <=> ONE-CS connection, to
  N-CSMS <=> 1-CS
- [ ] Aggregate information in both directions
- [ ] JSON version conversion
- [ ] WS version conversion
- [ ] JSON to WS conversion
- [ ] JSON versions to WS conversion

The design covers the first three. The conversions have no design yet.

## Settings

The proxy reads environment variables. It checks all of them at start. With a
wrong value it prints every problem and exits with code 2.

| Variable | Default | Purpose |
| --- | --- | --- |
| `OCPP_PROXY_MAIN_URL` | Required | The OCPP-J endpoint of the main CSMS, `ws://` or `wss://`. The proxy adds the identity of the station to its path |
| `OCPP_PROXY_DATABASE_URL` | Required | The PostgreSQL database, `postgres://USER:PASSWORD@HOST:PORT/DATABASE` |
| `OCPP_PROXY_LISTEN_ADDRESS` | `:9000` | Where the stations connect, `IP:PORT` or `:PORT` |
| `OCPP_PROXY_ADMIN_ADDRESS` | `127.0.0.1:9090` | Where health and metrics are served |
| `OCPP_PROXY_TLS_CERT_FILE`, `OCPP_PROXY_TLS_KEY_FILE` | None | The certificate and key for the stations (PEM). Set both, or neither |
| `OCPP_PROXY_MAIN_CA_FILE` | The CAs of the system | The CAs that sign the certificate of the main CSMS (PEM) |
| `OCPP_PROXY_LOG_RETENTION_DAYS` | `90` | How many days the message log keeps a message |
| `OCPP_PROXY_LOG_LEVEL` | `info` | `debug`, `info`, `warning` or `error` |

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
