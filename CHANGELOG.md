# Changelog

All notable changes to this project are listed in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
with the section names of Conventional Changelog. The project follows
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Bug Fixes

- The terminal UI of the example `two-csms` is the one of the tcsms that the
  example runs. The newest one needs a newer engine.

### Build System

- The example `two-csms` runs ocpp v0.4.0, with a Valkey server as its queue,
  and `tcsms`, which replaces `reference-csms`.
- `scripts/release.sh` also stops for an untracked file, and removes the local
  tag when a hook or a rule declines it at every push address of origin, so the
  release can run again.
- The integration tests and the example `two-csms` run on PostgreSQL 16, the
  oldest version that EVCore supports.

## [v0.1.1] - 2026-12-28

### Build System

- Dependabot looks for new versions on the first day of every other month, at
  00:00 UTC, and no longer every Monday.

## [v0.1.0] - 2026-12-27

### Features

- Read and check the settings from environment variables. The program prints
  every problem and exits with code 2.
- Read the envelope of an OCPP-J message, with `OCPPJ.Envelope`: the message
  types of OCPP-J 1.6, 2.0.1 and 2.1.
- Connect to a CSMS for one station, with TLS 1.2 or later, compression and
  WebSocket pings.
- Relay the messages between a station and the main CSMS, byte for byte. The
  CSMS accepts or refuses the station, and the proxy mirrors its answer and
  its close codes. A newer connection of a station replaces the older one.
- Serve `ws://` or `wss://` to the stations, with TLS 1.2 or later and the
  cipher suites of OCPP 2.0.1 A00.FR.318.
- Store every message in PostgreSQL, without passwords. A slow or missing
  database does not slow the relay.
- Connect a station to several systems at the same time: every system gets a
  copy, the main CSMS answers, and the others send the commands on their list.
- Translate the transaction ids of OCPP 1.6 between the station and each system.
- Take over when the main CSMS does not answer: a standby CSMS answers the
  station, or the proxy itself. The main CSMS gets the transaction messages
  later, in order, and then control returns to it.
- Show the connected stations and the messages that the main CSMS refused on
  the admin address.
- Serve health, readiness and Prometheus metrics on the admin address.

### Documentation

- Add the design and the plan of the first release.
- Record a load test with 9,500 stations.
- Add an example with two CSMSs and one station in Docker.

### Tests

- Charge with an EVerest station while the main CSMS is away, in CI.

### Build System

- Publish a container image for amd64 and arm64 with each release.
- Add CI: formatting, compiler warnings, Credo, Dialyzer, tests with a
  coverage floor of 70%, and markdownlint.
