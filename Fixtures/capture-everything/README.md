# Capture everything guest tools

Use these tools to test All Apps capture with controlled traffic. `make test` checks the origin arguments, attribution and workload helpers without starting the origins. For local runs, omit `--bind` and `--address` to use `127.0.0.1`. For guest runs, set `ORIGIN_IP` to the host's host-only IP reachable from your assigned guest. Pass the same concrete IPv4 or IPv6 literal without a zone identifier to both `certs --address` and the origin's `--bind`. If your client uses a fixture hostname, point it to the same IP. `CaptureLoad` takes the resulting URL through `--base`.

| File | Runs on | Entry point |
| --- | --- | --- |
| `capture_origin.py` | host | `python3 capture_origin.py certs --dir DIR --address "${ORIGIN_IP:?Set ORIGIN_IP}"`, then `python3 capture_origin.py serve --dir DIR --bind "${ORIGIN_IP:?Set ORIGIN_IP}" --port 8443 --port 18443` for the controlled TLS origin |
| `h2_origin.py` | host | `python h2_origin.py --dir DIR --bind "${ORIGIN_IP:?Set ORIGIN_IP}" --port 8443` for the domain-scope checks (N-a5) |
| `h3_origin.py` | host | `python h3_origin.py --dir DIR --bind "${ORIGIN_IP:?Set ORIGIN_IP}"` for the QUIC checks (N-a11) |
| `CaptureLoad.swift` | guest | the controlled HTTPS workload; build it as below |
| `capture_drive.py` | guest | `python3 capture_drive.py --fifo F --results R --out OUT --label LABEL -- bulk RUN 4 128`: runs one CaptureLoad command and samples CPU and load |
| `capture_attribution.py` | anywhere, on the collected files | joins one CaptureLoad run to the origin log, the acceptance trace and the provider flow counters |
| `observe_capture_breaker.sh` | guest | `bash observe_capture_breaker.sh NEW_OUTPUT_DIR RUN_ID COMMAND [ARG ...]`: watches for the breaker message and log loss around a workload (N-a8) |

Each script's docstring or header comment gives its options and output. `capture_origin.py`, `capture_drive.py` and `capture_attribution.py` need only the standard library, and `capture_origin.py certs` also runs `openssl`; `capture_drive.py` works with the guest's `/usr/bin/python3`. `h2_origin.py` needs the `h2` package and `h3_origin.py` needs `aioquic`: install each with pip in a virtual environment. Both serve the certificate from `capture_origin.py certs`.

Build CaptureLoad from the checkout and copy it to the guest:

```sh
xcrun swiftc -O -target arm64-apple-macos26.0 Fixtures/capture-everything/CaptureLoad.swift -o CaptureLoad
```
