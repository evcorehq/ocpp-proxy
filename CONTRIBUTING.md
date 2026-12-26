# Contributing

Thanks for your interest in improving `ocpp-proxy`.

## Quick start

- Install the prerequisites listed in [AGENTS.md](AGENTS.md).
- Run `make format` and `make check` before you open a pull request.

## Changes to OCPP behavior

Include:

- the spec section, table or requirement id;
- the message on the wire that shows the problem, if there is one;
- a test that fails with the old behavior and passes with the new one.

## Pull requests

- Keep each pull request small, with one subject.
- Add the tests that [docs/testing.md](docs/testing.md) section 3 asks for.
- Add a line to the `Unreleased` section of `CHANGELOG.md`, under the heading
  that fits: `⚠ BREAKING CHANGES`, `Features`, `Bug Fixes`, `Documentation`
  or `Build System`.

## Contributor License Agreement

By opening a pull request you accept the
[Contributor License Agreement](CLA.md). It assigns the copyright of your
contribution to Alexis Sánchez, the copyright holder, so that the project can
stay under one license holder and be relicensed in the future.

## Code of Conduct

This project follows [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md).
