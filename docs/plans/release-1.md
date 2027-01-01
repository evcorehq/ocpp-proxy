# Build plan: release 1, pass-through

**Goal:** a station connects to ocpp-proxy and works with one main CSMS as if it
were connected directly. The proxy logs every message.

**Architecture:** the station’s request reaches a Plug. The Plug starts one
session process for the station. The session connects to the CSMS first, and
only then does the Plug accept the station. The session relays text frames
unchanged and hands a copy to the message log.

**Stack:** Elixir 1.20.5, OTP 29.2.1, Bandit 1.16, WebSockAdapter 0.7,
Mint.WebSocket 1.0, Ecto SQL 3.15, PostgreSQL 16 or later.

**Design:** [design.md](../design.md).

## Global constraints

- One pull request per task, on a branch such as `feature/station-session`. Each
  one updates tests, docs and `CHANGELOG.md`.
- License MIT with the CLA. Text in plain language.
- Test first. Test levels follow `docs/testing.md`: unit, functional,
  integration, end to end. Coverage floor 70%.
- Every OCPP rule in the code cites its section.
- Frames are forwarded byte for byte. Nothing re-encodes JSON on the way
  through.
- No setting turns off the check of the CSMS certificate.
- Passwords never reach a log, a metric or the database in clear text.

## What could go wrong

Each line has a test in the task named after it.

1. The CSMS sends a command before the station’s upgrade is complete. The
   message must wait, not vanish (task 4).
2. A station sends nothing for several minutes. It must stay connected; the
   WebSocket library closes idle connections after 60 seconds by default (task
   4).
3. An unknown client uses a real station’s identity. It must not disconnect that
   station, because the CSMS has not accepted the login (task 5).
4. The main CSMS changes a station password through the proxy. The new password
   must not appear in the message log (task 6).
5. PostgreSQL is slow or down. The relay must not slow down (task 6).

## Files

| File | Responsibility |
| --- | --- |
| `lib/ocpp_proxy/settings.ex` | Reads and checks the environment variables |
| `lib/ocpp_proxy/application.ex` | Starts the processes in order |
| `lib/ocppj/envelope.ex` | Parses the OCPP-J envelope. Imports nothing from the proxy |
| `lib/ocpp_proxy/upstream.ex` | The WebSocket client towards a CSMS |
| `lib/ocpp_proxy/session.ex` | One process per station: relay, buffer, close |
| `lib/ocpp_proxy/station_plug.ex` | HTTP handshake with the station |
| `lib/ocpp_proxy/station_socket.ex` | WebSocket frames of the station |
| `lib/ocpp_proxy/message_log.ex` and `message_log/redact.ex` | Stores messages in batches, hides passwords |
| `lib/ocpp_proxy/metrics.ex` | Metrics and health pages |
| `test/support/fake_csms.ex`, `fake_station.ex` | Test doubles on real sockets |

## Tasks

### Task 1: Repo and settings

**Produces:** `OcppProxy.Settings.load(env :: map) :: {:ok, Settings.t()} |
{:error, [String.t()]}`

| Variable | Required | Default |
| --- | --- | --- |
| `OCPP_PROXY_MAIN_URL` | Yes | OCPP-J endpoint of the main CSMS, `ws://` or `wss://` |
| `OCPP_PROXY_DATABASE_URL` | Yes |  |
| `OCPP_PROXY_LISTEN_ADDRESS` | No | `:9000` |
| `OCPP_PROXY_ADMIN_ADDRESS` | No | `127.0.0.1:9090` |
| `OCPP_PROXY_TLS_CERT_FILE`, `OCPP_PROXY_TLS_KEY_FILE` | Both or none |  |
| `OCPP_PROXY_MAIN_CA_FILE` | No | The CAs of the system |
| `OCPP_PROXY_LOG_RETENTION_DAYS` | No | `90` |
| `OCPP_PROXY_LOG_LEVEL` | No | `info` |

- [ ] Create the project with `mix new ocpp_proxy --sup`, the license, CLA,
  `AGENTS.md`, `docs/testing.md` and the CI workflow. CI runs `mix format
  --check-formatted`, `mix compile --warnings-as-errors`, `mix credo --strict`,
  `mix dialyzer` and `mix test --cover`.
- [ ] Write tests: every required variable missing gives one error each, all in
  one answer; a certificate without a key is an error; an `http://` main URL is
  an error; the defaults match the table.
- [ ] Implement `load/1`. The program prints every error and exits with code 2.
- [ ] CI is green. Merge.

### Task 2: OCPP-J envelope

**Produces:** `OCPPJ.Envelope.parse(text :: binary) :: {:ok, Envelope.t()} |
{:error, reason :: atom}` with the fields `type`, `id`, `action` and `payload`.
`type` is `:call`, `:call_result`, `:call_error`, `:call_result_error` or
`:send`.

- [ ] Write tests for message types 2, 3 and 4 (OCPP-J section 4.2), and for the
  two types that OCPP 2.1 adds. Take the examples from the specification.
- [ ] Write tests for bad input: not JSON, not an array, unknown type, empty
  array, id that is not text. Each returns `{:error, _}`.
- [ ] Write a property test with StreamData: `parse/1` never raises, for any
  binary.
- [ ] Implement with the built-in `JSON` module. Merge.

### Task 3: Connection to the CSMS

**Produces:**

- `Upstream.start_link(owner: pid, url: String.t(), identity: String.t(),
  subprotocols: [String.t()], authorization: String.t() | nil, ca_file: Path.t()
  | nil)`
- `Upstream.send_text(pid, binary) :: :ok` and `Upstream.close(pid, code,
  reason) :: :ok`
- Messages to the owner: `{:upstream, :open, subprotocol | nil}`, `{:upstream,
  :refused, http_status}`, `{:upstream, :unreachable, reason}`, `{:upstream,
  :text, binary}`, `{:upstream, :closed, code, reason}`

- [ ] Write functional tests against `FakeCsms`: the path keeps the
  percent-encoding of the station (`RDAM%20123`, OCPP-J 1.6 section 3.1.1); the
  `Authorization` and `Sec-WebSocket-Protocol` headers arrive unchanged; a 401
  and a 404 give `:refused`; a closed port gives `:unreachable`.
- [ ] Write TLS tests: a certificate from another CA, an expired one and one for
  another host name are all refused.
- [ ] Write a test with compression on and off: the text is the same.
- [ ] Implement with `Mint.WebSocket` and `PerMessageDeflate`, TLS 1.2 or later.
  Connect timeout 10 seconds. Ping every 30 seconds; two missed answers close
  the connection. Merge.

### Task 4: Station session

**Consumes:** `Upstream`.

**Produces:**

- `Session.start(station_facts) :: {:ok, pid, subprotocol | nil} | {:refused,
  http_status} | {:unreachable, term}`
- `Session.attach(pid, socket_pid) :: :ok` and `Session.from_station(pid,
  binary) :: :ok`
- Messages to the socket: `{:to_station, binary}`, `{:close_station, code,
  reason}`

- [ ] Write tests on real sockets with `FakeCsms` and `FakeStation`: frames
  arrive in order and byte for byte in both directions, including odd spacing
  and key order in the JSON.
- [ ] Write a test: a command that the CSMS sends right after it accepts reaches
  the station after `attach`.
- [ ] Write a test: a silent station is still connected after 90 seconds. Use a
  short ping interval so that the test stays fast.
- [ ] Write tests: when the CSMS closes, the station’s connection closes with
  the same code (2.0.1 Part 4, section 6.3); when the station closes, the CSMS
  connection closes; when a session crashes, other sessions continue.
- [ ] Implement `Session` as a `GenServer` under a `DynamicSupervisor`, with
  restart `:temporary`. The library’s idle timeout is off; our ping replaces it.
- [ ] Merge.

### Task 5: Station listener

**Consumes:** `Session.start/1`.

- [ ] Write tests: the identity is the last segment of the path; the station
  gets the subprotocol that the CSMS chose; a refusal by the CSMS reaches the
  station with the same status; an unreachable CSMS gives 503.
- [ ] Write tests: without a shared subprotocol, the handshake completes without
  the header and the connection closes (OCPP-J 1.6, section 3.2).
- [ ] Write tests: a binary frame closes with 1003; a message above 1 MiB closes
  with 1009.
- [ ] Write a test: a second connection with the same identity replaces the
  first one **only after** the CSMS accepts it.
- [ ] Write TLS tests: TLS 1.1 is refused; an RSA and an ECDSA certificate both
  work.
- [ ] Implement `StationPlug` and `StationSocket` on Bandit. Merge.

### Task 6: Message log

**Produces:** `MessageLog.record(entry) :: :ok`, which never blocks.

Table `ocpp_proxy_messages`: `id`, `session_id`, `sequence`, `station_identity`,
`direction`, `subprotocol`, `type`, `message_id`, `action`, `frame`, `parsed`,
`recorded_at`. Unique on `session_id` and `sequence`.

- [ ] Write integration tests on PostgreSQL 16: every frame of a session is
  stored once and in order; a message that is not valid OCPP-J is stored with
  `parsed = false` and is still forwarded.
- [ ] Write tests for `Redact`: the value of `AuthorizationKey` in
  ChangeConfiguration (1.6) and of `BasicAuthPassword` in SetVariables (2.0.1
  and 2.1) is stored as `***`. The forwarded frame is unchanged.
- [ ] Write a test: with PostgreSQL stopped, 1,000 messages still pass. The
  metric of dropped entries shows the loss.
- [ ] Write a test: entries older than the retention time are deleted.
- [ ] Implement a batching writer: at most 500 entries or 200 ms per batch, and
  at most 50,000 entries waiting. Merge.

Release 3 needs a stricter rule: transaction messages must be stored **before**
the proxy answers the station. This log does not promise that.

### Task 7: Metrics and health

- [ ] Write tests for `GET /health`, `GET /ready` (PostgreSQL answers) and `GET
  /metrics` on the admin address. No station identity appears as a metric label.
- [ ] Implement these metrics: connected stations, frames by direction and type,
  answer time by action, refused and lost CSMS connections, log entries waiting
  and dropped. Merge.

The metrics use the Prometheus format. The Erlang library for OpenTelemetry
metrics is still marked experimental. Traces with OpenTelemetry follow in
release 2.

### Task 8: Container and end-to-end test

- [ ] Write the `Dockerfile` (a `mix release`, not run as root) and an example
  compose file.
- [ ] In `evcorehq/ocpp-conformance`, add the target `engine-proxy`: the engine
  target with the proxy in front of it.
- [ ] Run the same Octane stories directly and through the proxy, for 1.6, 2.0.1
  and 2.1 and security profiles 1 and 2. **The results must be the same.**
  Explain every difference before the merge.
- [ ] Repeat the boot stories against CitrineOS v2.1.0.

### Task 9: Load test and release

- [ ] Write a load tool in `bench/` that opens many stations with real
  WebSockets. Measure memory per station and the added delay at 1,000, 5,000 and
  10,000 stations.
- [ ] Write the numbers in the README, with the machine that produced them.
  Promise nothing that we did not measure.
- [ ] Finish the README and publish v0.1.0 with a signed tag.
