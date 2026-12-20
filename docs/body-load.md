# Body storage under load

Use this manual check to compare the bundled engine with response storage off and on. Background activity can affect timings. Investigate any missing traffic or incomplete bodies.

## Run on a quiet Mac

Finish builds and other tests first. From a [Debug checkout](../docs/development.md#build-and-test), run the following command. Record the revision, machine load and any overlapping work.

```sh
engine=DerivedData/Build/Products/Debug/Mitten.app/Contents/Helpers/mitmproxy.app/Contents/MacOS/mitmdump
python3.12 -B Tests/body_load.py "$engine" --rounds 3 --seconds 30
```

The [driver](../Tests/body_load.py) sends 100 requests per second to a loopback reverse proxy. Each second includes 86 small JSON responses, nine compressed JSON responses and five chunked downloads, each 5 MiB by default. Each round normally runs storage off, then on. The default three pairs take just over three minutes. At least two pairs are required. On a repeat, add `--reverse-order` to run storage on before off in each pair and check for an order effect. Keep the samples and their `pairOrder` together. The driver exercises the production hooks without the native window, CLI or Network Extension. It uses the existing body limits and retires only response files whose complete records have arrived, two seconds after observing those records.

To check when a completed body is reported and to vary the transfer size, run a separate diagnostic pass. Choose 2, 5 or 8 MiB per download. Use the same size and duration on both revisions.

```sh
python3.12 -B Tests/body_load.py "$engine" --rounds 3 --seconds 15 --download-mib 8 --receipt-times --reverse-order
```

With `--receipt-times`, the host stamps each decoded batch with its monotonic clock after acquiring the reader lock. In each storage-on sample, `evidenceCount` is the number of matched responses and complete body records for that response type. Missing evidence fails the check. `storedP50ms`, `storedP95ms`, `storedP99ms` and `storedMaxMs` measure the interval from the response event to the stored record. `storedFromStartP95ms` starts at the client task instead. Two events in one batch can have the same timestamp. These intervals can include bridge batching, socket delivery, decoding and lock contention. They do not measure disk write time alone or when the inspector redraws. Timing fields with no matching records are `null`. Compare these diagnostics manually across storage-on runs. The timing gate uses client latency and event-loop stalls.

## Read the result

The JSON report keeps each sample under `off` and `on`. Pair entries by position. Each request path includes a `marker` for the sample and an ordinal for the request. The report includes actual wire payload sizes (without HTTP framing), per-kind latency, scheduled start delay, and the receipt ledger. The summary reports the median of each response type's per-run p95 values, counts of late ticks, stalls per minute and the round numbers that missed each budget.

- **Latency.** In each pair, allow the larger of 5 ms and 10% over that control's p95 for each response type. A very fast run cannot cancel slower ones. Latency runs from the start of the client task to the end of the response. Schedule wait runs from the planned start to the client task start and is reported separately at p50, p95 and maximum. A sample fails as invalid if more than 5% of client task starts were over 50 ms late. The separate origin arrival p50, p95 and maximum come from the planned start to the origin receiving each marked request, and include time spent connecting and in the proxy. The driver cancels outstanding clients if the planned duration plus 30 seconds expires.
- **Event loop.** Sample every 10 ms. Count every tick more than 50 ms late. Flag a pair if storage adds more such stalls or the worst lag exceeds both 50 ms and the control maximum by more than 10 ms. Counts compare equal request workloads. Rates use total elapsed time. Only the five longest non-GC stalls appear individually.
- **Garbage collection.** Report stalls overlapping a collection separately, with 5 ms tolerance. A warning identifies ambiguous stalls over 50 ms. The timestamps cannot establish how much of the delay the collector caused. For comparison with prior measurements, the existing paired gate uses non-overlapping stalls. The all-stall totals, rates, maximum lag and equivalent over-budget rounds show how sensitive the decision is to that classification. A warning identifies when including overlapping stalls changes the recurring loop-regression decision.
- **Decision.** A timing miss warns unless the same metric breaches its budget in a strict majority of pairs. That means two of three or both of two. A warning alone exits zero. A recurring regression exits nonzero. Keep isolated spikes in the record and profile before changing the writer.
- **Integrity.** In each mode, every planned request must have one client result with matching status, echoed marker and exact payload bytes, one origin request and completed response, and one bridge request head, request completion and response tied to the same flow ID. With storage on, each response ID must have exactly one complete stored record with the expected plaintext and encrypted disk sizes, and exactly one actual file receipt, retained or evicted. With storage off there must be no stored records or files. This load check validates the traffic bytes and storage metadata and sizes. Authenticated body reads and round trips are exercised separately by the existing `body_origin.py` and encrypted spool tests, outside the timed work.
- **Other failures.** Failed requests in either mode, an invalid receipt ledger, a drop over 10% in best throughput or a peak RSS increase over 64 MiB fail independently. Missing RSS samples or sampling errors also invalidate the result. After the traffic window, the driver waits for origin and response receipts, then uses the production flush command with a five-second bound per step. The event reader stays connected through engine exit and must receive a clean EOF without a partial frame. The report includes reader diagnostics, sampling state and drain results. An interrupted sample preserves earlier completed samples and reports failure.

The [unit checks](../Tests/test_body_load.py) exercise decisions and measurement boundaries. Run them independently with `python3.12 -B -m unittest discover -s Tests -p test_body_load.py`.
