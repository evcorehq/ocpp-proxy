# Two CSMSs and one station

This example runs `ocpp-proxy` between one charging station and two CSMSs:

```text
station ── proxy ─┬─ main:    engine and reference-csms
                  └─ support: engine and reference-csms
```

The station is [virtual-evse](https://github.com/evcorehq/virtual-evse): EVerest,
the software of real stations, with a simulated car.

You need Docker with Compose 2.24 or later, `curl` and `jq`. The terminal UI also
needs Go 1.26 or later. The ports 18080, 18081, 18180, 18181, 19000 and 19090
must be free.

## Try it

1. Start everything. The first time takes some minutes.

   ```sh
   ./demo.sh up
   ```

2. Open the terminal UI of each CSMS in its own terminal. Both show the station
   `CP001`.

   ```sh
   ./demo.sh tui main
   ./demo.sh tui support
   ```

3. Start a charge. It appears in both CSMSs.

   ```sh
   ./demo.sh charge
   ```

4. Stop the main CSMS, and look who is in control. After about 10 seconds it is
   `support`.

   ```sh
   ./demo.sh main-down
   ./demo.sh state
   ```

5. End the charge from the support CSMS. Then take the car away and charge again.
   The support CSMS accepts the card.

   ```sh
   ./demo.sh stop-charge
   ./demo.sh unplug
   ./demo.sh charge
   ./demo.sh unplug
   ```

6. Start the main CSMS again. It gets the messages that it missed, and control
   returns after 15 healthy seconds. Now both CSMSs know both charges.

   ```sh
   ./demo.sh main-up
   ./demo.sh history
   ./demo.sh state
   ```

7. Stop everything and delete the data.

   ```sh
   ./demo.sh down
   ```

`./demo.sh messages` shows each message with its sender and receiver.

## More to try

- **Permissions:** send `ClearCache` from the support UI (press `:`). It gets a
  `SecurityError`, because [systems.json](systems.json) does not list it.
- **No CSMS at all:** stop the support CSMS too, with
  `docker compose stop support-gateway`. The proxy answers the station by itself
  and accepts the card that the main CSMS accepted before.
- **Your own station:** connect it to `ws://localhost:19000/CP001`.

`./check.sh` runs these steps as a test. CI runs it for every change.
