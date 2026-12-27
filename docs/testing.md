# Testing policy

This is the testing policy of the EVCore repositories, written for Elixir.
The levels and principles are the same everywhere.

## 1. The four levels

A test's level is set by what it depends on, never by its runner or its size.

| Level | Folder | May depend on | Examples here |
| --- | --- | --- | --- |
| Unit | `test/unit` | Nothing: no I/O, no clock, no environment, no disk | Settings, the OCPP-J envelope |
| Functional | `test/functional` | Hand-written fakes, local sockets, temporary files | The relay between a fake station and a fake CSMS |
| Integration | `test/integration` | Real PostgreSQL 19 in Docker | The message log |
| End to end | `examples/two-csms/check.sh` | The whole running system | A charge while the main CSMS is away |

- Anything replaced by a fake is functional, never unit.
- Anything that starts a container is integration.

## 2. Principles

- Prove behaviour at the lowest level that can.
- The spec decides. A test of an OCPP rule cites its section.
- Never fake SQL.
- Fakes are hand-written, narrow and on real sockets. No mocking library.
- Tests never share state.
- Wait on messages, not on time. A timeout may only bound a wait.
- Test by risk, not by count. Coverage is the floor.

## 3. What a change owes

| Code | Owes |
| --- | --- |
| A spec rule | Unit tests of the rule, refusals included |
| Station login, TLS | A test of each refusal: missing, wrong, expired |
| A parser of station or CSMS input | A property test: it never raises |
| State that several processes change | A test that runs the competing calls at once |
| Behaviour a certification test case checks | An Octane story |

## 4. Coverage

`mix test --cover` fails below 70% for the whole project.
