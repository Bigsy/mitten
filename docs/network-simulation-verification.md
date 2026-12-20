# Verify network simulation

Run `make test` with the [bundled runtime](../Engine/Runtime/runtime.lock.json). The wire tests cover [mixed HTTP versions](../Tests/network_simulation_origin.py) and [HTTP/2](../Tests/simulation_h2_origin.py).

## Check the running app

1. Start a [Proxy Listener](proxy-listener.md) and use the [Parcel fixture](../Fixtures/parcel_network.py) to send a baseline POST. Give each request a unique `X-Mitten-Test` header. Match its echoed value and payload digest to the origin receipt.
2. Right-click the baseline request, choose **Simulate Network…** and save an exact **Any App** rule. Enable it and wait for confirmation. Check that a different path remains unaffected.
3. Add 500 ms of latency to a small request and compare time to first response headers against the baseline.
4. Cap upload at 512 KiB/s and download at 1 MiB/s. Send 2 MiB and request 4 MiB. Each transfer should take about four seconds. Measure upload at the origin and download at the client.
5. Try offline, timeout and dropped connections separately. Expect a local 503, a disconnect after the configured delay and an immediate disconnect respectively. Check that the origin received no HTTP requests for those markers.
6. Choose **Stop Simulation** during a transfer. Verify the payload arrives intact and a fresh request runs without limits. Reopen Mitten and confirm saved rules start disabled.

Repeat with [All Apps capture](single-app-installation.md) and executable scope. Send the same request from a second executable and verify only the selected client is affected.
