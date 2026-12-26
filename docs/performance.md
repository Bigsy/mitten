# Performance under sustained traffic

Use this benchmark to compare two builds of Mitten while synthetic traffic arrives. It drives the real event socket,
`FlowStore` and traffic window with the busy fixture, offline and without the engine or the Network Extension.

## Build

The fixture and probe are Debug only, so build the Debug configuration with optimisation on. Give each build its own
folder so that two can be alternated.

```sh
xcodebuild -project Mitten.xcodeproj -scheme Mitten -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath DerivedData/bench SWIFT_OPTIMIZATION_LEVEL=-O SWIFT_COMPILATION_MODE=wholemodule ENABLE_DEBUG_DYLIB=NO build
```

Build both revisions with the same
[probe](../Mitten/UI/BusyBench.swift), [fixture](../Mitten/UI/BusyPreview.swift),
[preview wiring](../Mitten/UI/TrafficWindow+Preview.swift) and [runner](../Scripts/bench-traffic.py).
Those four files are the whole harness.

## Run

```sh
python3 -B Scripts/bench-traffic.py --app base=/path/to/base/Mitten.app --app new=DerivedData/bench/Build/Products/Debug/Mitten.app \
  --repeats 3 --seconds 40 --fail-over 10
```

Give each build a unique label and use at least one repeat. Timed runs accept 5 to 600 seconds.
A comparison with `--fail-over` requires at least two builds and a finite, nonnegative percentage.
It fails if neither instructions nor CPU can be compared across all repeats.
Percentiles use the nearest rank, so p95 of 100 sorted samples is the 95th sample.

Each run opens one preview window in the background, plays 20 batches a second of five exchanges (200 frames a second),
waits for the report and closes that window. Builds alternate inside every scenario, and the order rotates with each
repeat. `--list` names the scenarios and `--scenario` picks some. With `--fail-over`, the command fails when
the last build exceeds the first build's median work by more than the percentage given. Traffic runs always
fail if the frame ledger is missing or invalid, or if any planned frame was lost. Only `idle` runs without a ledger.

| Scenario | What it loads |
| --- | --- |
| idle | A live window with 5,000 rows and no traffic |
| fill | An empty table filling, nothing selected |
| evict, evict-selected | A full table evicting, without and with a selected row and its inspector |
| domains | A full table evicting while new exchanges spread over 300 domains in the sidebar |
| filter-text, filter-host, filter-status, filter-body | A full table behind a text, host, status or body filter |
| large-text, large-json, binary | 64 KiB truncated text, 48 KiB JSON and 5 MiB binary responses |
| websocket | HTTP plus eight sockets at 200 messages a second, with a socket selected |
| interact | Selecting rows and scrolling while traffic arrives |
| minimised | The full table with its window in the Dock |
| stored, legacy-order | Encrypted bodies in the spool, and start times that differ from arrival order |
| filter-fullbody | Same workload as `stored` with `fullbody:status` active. Compare these two scenarios to check search under eviction. |
| trace | Same workload as `stored`. Trace `quantity` once during capture and return to the table. The run requires a completed trace with a match. The result JSON reports the trace duration. |

## Read the table

- **Instructions and cycles a second** measure work whatever speed the cores ran at. They repeat to about 0.2% between
  runs on the same Mac. Compare builds on these. A virtual machine reports neither.
- **CPU %** is CPU time. It understates an improvement, because a process with less to do is run at a lower clock
  speed and so takes longer over each instruction.
- **Stall** is how long a 100 Hz ping waited for the main thread: p95, p99, the worst, and how many a minute passed 50 ms.
- **Apply** is `FlowStore.apply` for one delivery. **Delivery** runs from the reader handing a batch to the main
  thread to its acknowledgement.
- **Frames applied** and **Lost** come from the fixture's ledger. Every planned frame must be applied.
- **Select** and **Scroll** are the time from a selection or scroll step to the main run loop finishing the work it caused.

A window opened in the background is usually hidden behind others. AppKit still lays out and draws it, so the work
is measured, but check `window.visibleAtEnd` in a run's `result.json` before quoting stall figures as what a user sees.
Outside the benchmark a covered or minimised window holds its table and totals until it can be seen. Benchmark windows
keep them live so that covered runs still measure that work. Only `minimised` lets its window hold them.
`sample` suspends the process for each sample, so use profiles for shares of busy time and never for totals.
