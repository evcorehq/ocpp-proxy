# AGENTS.md

This file is for people and coding agents who change `ocpp-proxy`. It lists
the tools you need, the commands to run and the rules of the project.
[CONTRIBUTING.md](CONTRIBUTING.md) explains the pull request process.

## What this repository is

`ocpp-proxy` is a Local Controller (OCPP 2.0.1 Part 4, section 6) that lets
one charging station work with several CSMSs. [docs/design.md](docs/design.md)
says what it does and why.

It is not a CSMS. Tariffs, drivers and billing belong to the CSMS. The
WebSocket gateway of the evcore engine is another program:
[ocpp-gateway](https://github.com/evcorehq/ocpp-gateway).

## Terminology

| Term | Meaning |
| --- | --- |
| Station | A Charge Point (OCPP 1.6) or Charging Station (2.0.1, 2.1) |
| Session | One connected station with its connections to the CSMSs |
| Upstream | The connection from the proxy to one CSMS |
| Main CSMS | The CSMS that owns the station and its history |

## Prerequisites

- Elixir 1.20.5 and Erlang/OTP 29.2.1 (`.tool-versions`).
- `make` and `git`.
- Docker, for the integration tests.
- [Node.js](https://nodejs.org/), for `make lint-md`.

## Commands

| Command | What it does |
| --- | --- |
| `make setup` | Get the dependencies |
| `make check` | Lint and test: what CI checks |
| `make lint` | Formatting, compiler warnings, Credo, Dialyzer and Markdown |
| `make test` | Every test level, with the coverage floor |
| `make test-unit`, `make test-functional`, `make test-integration` | One test level |
| `make format` | Format the code |

## Rules

- **Spec first.** Every OCPP rule in the code cites its section. When the
  code and the spec differ, the spec wins. The spec source is the repository
  `aasanchez/ocpp.md`. When the spec is not conclusive, follow EVerest
  (libocpp) and cite it.
- **Forward, do not rewrite.** A frame passes byte for byte. Nothing encodes
  the JSON again, except where the design says that the proxy changes a field.
- **`OCPPJ` stands alone.** The modules in `lib/ocppj` import nothing from
  the proxy.
- **No secret leaves memory.** A password never reaches a log, a metric or
  the database in clear text.
- **TLS checks stay on.** No setting turns off the check of a certificate.
- **Few dependencies.** Name each new package in the README, with its reason.
- **Tests follow [docs/testing.md](docs/testing.md).**
- **Definition of done.** A change updates the tests, module docs, README and
  a line under `Unreleased` in `CHANGELOG.md`, in the same pull request.
- **Branches** follow [Conventional Branch](https://conventionalbranch.org/).
  **Commits** follow
  [Conventional Commits](https://www.conventionalcommits.org/).
- **No AI attribution** in commits, pull requests, issues, reviews or code
  comments.
- **Plain language** (ISO 24495-1) in docs and error text: lead with the
  point, short sentences, active voice.
