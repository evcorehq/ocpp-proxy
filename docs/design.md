# ocpp-proxy design

## Purpose

ocpp-proxy lets one charging station work with several CSMSs and other platforms
at the same time. One CSMS is the main one. The others may watch, send the
commands they are allowed to send, and take over while the main CSMS is down.

It is optional. A station can still connect directly to our engine or to any
other CSMS. An operator adds the proxy when one CSMS is not enough.

**First use case:** a support team watches the stations and helps drivers, also
while the main CSMS is down.

The goals are:

- The station and the main CSMS work as if they were connected directly.
- Monitoring, support and ending a charge keep working during an outage.
- The main CSMS always ends up with the full history of transactions.
- The proxy works in front of any CSMS that speaks OCPP-J 1.6, 2.0.1 or 2.1.

These are not goals:

- It is not a CSMS. It has no tariffs, billing or driver accounts.
- It does not translate between OCPP versions.
- It does not replace `ocpp-gateway`. That program is part of our engine and
  moves text to our core without reading it.

**It would be a failure if** a driver were worse off with the proxy than without
it, or if a transaction were lost without anyone knowing.

### What the specification says

OCPP 2.0.1 describes this role as a **Local Controller** (Part 4, section 6). It
is more than a Local Proxy, which only routes messages. OCPP 1.6 describes a
Local Controller only for smart charging, so the proxy follows the 2.0.1 rules
there too.

| Rule in Part 4 | What the proxy does |
| --- | --- |
| The CSMS cannot notice whether the station connects directly (6.1) | Opens one connection per station to the main CSMS, with the same URL path and identity |
| Close the station’s connection when the CSMS is lost, **unless** the controller can answer the station and forward transaction messages later (6.3) | Meets the exception. When it cannot, it closes the connection |
| Close the connection to the CSMS when the station is lost (6.3) | Closes it for every CSMS |
| Its own message ids never collide with those of the CSMS (6.4) | Uses UUIDs |
| Answers to its own messages never reach the CSMS (6.4) | Sends each answer only to the system that asked |
| Uses its own certificates, never those of the station or the CSMS (6.5) | Needs one certificate per role for security profile 3 |

OCPP describes one CSMS. Several CSMSs at once, permissions and takeover are our
design, not part of the standard.

## Behaviour

### Who controls the station

Exactly one system is **in control** of a station at any time. The system in
control answers the station’s requests. Normally that is the main CSMS.

| System | Receives a copy | Sends commands | Answers the station |
| --- | --- | --- | --- |
| Main CSMS | Everything | All | Yes, while healthy |
| Standby CSMS | Everything except card checks | Those on its list | Only during a takeover |
| Other platform | Events | Those on its list | Never |

- **Permissions** are a list of OCPP actions per system. A new system starts
  with an empty list, so it can only watch.
- **A copy never answers.** The proxy discards what a watching CSMS replies,
  except the transaction id it assigns.
- **Commands take turns.** OCPP-J allows one open request in each direction. The
  proxy queues commands per station, and those of the main CSMS go first.
- **Later messages find their sender.** For example, a report goes back to the
  system that asked for it.

### Transaction ids

In OCPP 1.6 the CSMS assigns the `transactionId`, so each CSMS has a different
one for the same charge. The proxy stores all of them and puts the right one in
each message.

The station normally gets the id of the main CSMS, so the proxy can be removed
safely. If a charge starts during an outage, the proxy assigns the id. In OCPP
2.0.1 and 2.1 the station creates the id, so nothing needs translating.

### Health checks

The checks work like Kubernetes probes and run for each station connection. An
open connection is not enough: the CSMS must also answer WebSocket pings and
real OCPP requests in time.

| Setting | Proposed default |
| --- | --- |
| Time between checks | 10 seconds |
| Time to wait for an answer | 5 seconds |
| Failures before the CSMS counts as down | 3 |
| Healthy time before control returns | 5 minutes |

### When the main CSMS goes down

1. The proxy keeps the station connected.
2. The first healthy standby takes control. If there is none, the proxy answers
   by itself.
3. The proxy stores every transaction message for the main CSMS.
4. The main CSMS returns. The proxy sends it the stored messages in their
   original order, with their original timestamps.
5. When the queue is empty and the healthy time has passed, control returns
   automatically.

An operator can also move control by hand, for example for planned maintenance.

| During the outage | Works? |
| --- | --- |
| Monitoring, support commands, ending a charge | Yes |
| Running charges | Yes, they continue and are recorded |
| New charge, standby can check cards | The standby decides |
| New charge, card accepted before by the main CSMS | Yes, until the card or the memory expires (proposed: 24 hours) |
| New charge, unknown card | No |
| Station that the main CSMS never accepted | No, the proxy refuses the connection |

The proxy must remember cards because the station stays online. An online
station does not use its own offline rules (OCPP 1.6, section 3.5). Two settings
change this rule: refuse every new charge, or accept every card.

### Reconciliation

- **With any CSMS:** the stored transaction messages are sent over OCPP. OCPP
  1.6 (section 3.7) says a CSMS should process late messages like any other.
- **With a CSMS that supports more:** it reads the full log through an API. The
  log shows who was in control, each command, its sender and its answer.
- **Gaps are visible:** if the main CSMS keeps refusing a message, the proxy
  stops retrying and lists that transaction as not reconciled.

One limit remains. A standby may accept a card that the main CSMS would refuse.
The main CSMS learns this only after the energy was delivered.

## How it is built

The proxy is one Elixir program with PostgreSQL. Each station has its own
process, so a crash in one session does not touch the others.

```mermaid
flowchart LR
  S[Station] -- OCPP --> P
  subgraph proxy[ocpp-proxy]
    P["Station session, one per station<br>Decides who is in control<br>Queues commands, checks permissions<br>Translates transaction ids<br>Checks the health of each CSMS"]
    A["API<br>Events, commands, log, control by hand"]
    P --- A
  end
  P -- OCPP --> M[Main CSMS]
  P -- OCPP --> B[Standby CSMS]
  O[Other platform] -- HTTP --> A
  proxy --- D[("PostgreSQL<br>History, queues, ids, remembered cards")]
```

### Reading OCPP without rewriting all our libraries

Our Go libraries do not run in Elixir, so the proxy reads as little as it can:

1. It parses the OCPP-J envelope of every message: type, id and action.
2. It reads the content of only the few actions that it must understand, such as
   Authorize, StartTransaction, StopTransaction, MeterValues,
   RemoteStopTransaction and TransactionEvent.
3. It forwards every other message exactly as it arrived.

When it must change an id, it changes only that field. The tests use the
official JSON schemas in `ocpp.md`. The envelope code is a separate library
inside the repo, so that others can use it alone.

### Storage

PostgreSQL holds the message log, the queue for each CSMS, the transaction ids,
the remembered cards and the current state of control. A restart of the proxy
loses no stored message.

If PostgreSQL is down, the proxy keeps relaying while the main CSMS is healthy.
It does not start a takeover, because it could lose transactions. If the main
CSMS is also down, the proxy closes the station’s connection. The station then
queues its own messages, as the specification intends.

### Several proxy nodes

A load balancer sends each station to one node, and that node holds all its
connections. PostgreSQL records which node owns the station, and the newest
connection wins. When a node stops, its stations reconnect to another node,
which continues from the stored state. The first releases run on one node.

### Libraries

| Need | Choice | Version, December 2026 |
| --- | --- | --- |
| Language and runtime | Elixir on Erlang/OTP | 1.20.5 on 29.2.1 |
| WebSocket for stations | [Bandit](https://hex.pm/packages/bandit) with [WebSockAdapter](https://hex.pm/packages/websock_adapter) | 1.16.0, 0.7.2 |
| WebSocket to each CSMS | [Mint.WebSocket](https://hex.pm/packages/mint_web_socket) | 1.0.6 |
| PostgreSQL | [Ecto SQL](https://hex.pm/packages/ecto_sql) with [Postgrex](https://hex.pm/packages/postgrex) | 3.15.0, 0.23.1 |
| Traces (metrics use the Prometheus format) | [OpenTelemetry](https://hex.pm/packages/opentelemetry) | 1.7.0 |
| Property tests | [StreamData](https://hex.pm/packages/stream_data) | 1.4.0 |

The proxy does not need Phoenix. A web page for operators can come later.

## Security

The proxy can read and change every message, so a break-in affects all its
stations. TLS ends at the proxy, and it opens a new TLS connection to each CSMS.
It always checks the certificate of the CSMS, and no setting turns this off.

- **Station login (profiles 1 and 2):** the proxy passes the station’s password
  to the main CSMS, which accepts or refuses the station.
- **Login during an outage:** the proxy stores only a salted hash of the last
  password that the main CSMS accepted, and checks the station against it. The
  password itself stays in memory while the station is connected, so the proxy
  can log in again when the main CSMS returns.
- **Login to other CSMSs:** each one has its own credentials, stored encrypted.
- **Client certificates (profile 3):** the proxy checks the station’s
  certificate and uses its own certificate towards the CSMS. The CSMS must trust
  it. This comes after the first releases.
- **API:** each platform has its own token and its own permission list. Every
  command is logged with its sender.
- **Personal data:** the log holds card ids. The operator sets how long the
  proxy keeps them, but messages not yet reconciled are never deleted.

## Approaches considered

The choice of Elixir was made on 27 December 2026.

| Approach | For | Against |
| --- | --- | --- |
| Go | Reuses our OCPP libraries and tools | We write the isolation and node coordination ourselves |
| **Elixir (chosen)** | One isolated process per station, and clustering is built in | Our Go libraries do not work there, and it is a second language to maintain |
| Elixir for connections, Go for OCPP | Keeps both strengths | Two programs with a new protocol between them |

Reading only a few actions keeps the cost of the second language low.

## Releases

1. **Pass-through.** One main CSMS, OCPP 1.6, 2.0.1 and 2.1, security profiles 1
   and 2, message log and metrics. When the main CSMS is lost, the proxy closes
   the station’s connection.
2. **Several systems.** Copies to other CSMSs, permissions, the command queue,
   id translation, and the API for other platforms.
3. **Takeover and reconciliation.** Health checks, limited mode, remembered
   cards, return of control, and the list of transactions not reconciled.
4. **Scale and profile 3.** Several nodes, client certificates and packages.

## Tests

- **The CSMS notices nothing:** Octane runs against a CSMS directly and then
  through the proxy. The results must be the same.
- **No transaction is lost:** `virtual-evse` runs charges while the test stops
  the CSMS, the proxy and PostgreSQL. Afterwards, the main CSMS must hold every
  transaction, or the proxy must list it as not reconciled.
- **Load:** we measure how many stations one node holds, early in release 1,
  before we promise a number.

## Decisions

The design was approved on 27 December 2026, with these four points:

- The first use case is the support team.
- The releases follow the order above. Takeover comes third because it needs the
  parts of release 2.
- The repo is `evcorehq/ocpp-proxy`, under MIT and the CLA.
- The defaults are 10 seconds, 5 seconds, 3 failures, 5 minutes, and 24 hours
  for cards.

## Left to the implementation

- What happens when the main CSMS changes the station’s password or its CSMS
  address through the proxy. The first must update the stored login. The second
  would move the station away from the proxy.
- How to keep the ids of charging profiles, reservations and reports from two
  systems apart.
- The exact list of actions that the proxy reads for each OCPP version.
