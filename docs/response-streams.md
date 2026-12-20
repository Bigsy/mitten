# Inspect live response streams

Select a request that returns server-sent events (SSE) or newline-delimited JSON. Open **Response → Stream**. The request can still be pending. Use **Follow** to keep the newest data in view. Scrolling manually stops following.

## Read the records

- **Server-sent events** appear after a blank line terminates the event. Multiple `data:` lines form one value. Mitten shows the event type, ID, retry field and comments when available. A heartbeat comment by itself is visible without a data event.
- **Newline-delimited JSON** shows each terminated line separately. Invalid JSON and invalid UTF-8 are marked. A broken line does not stop later records from appearing.
- **Undispatched tail** and **Unterminated line** identify data still waiting for a boundary. A connection ending does not turn an unfinished event into a complete one.
- A reconnect appears as a separate exchange. Check the new request’s `Last-Event-ID` header to see what the client asked to resume. Mitten does not join two connections or reconnect for you.

## Live coverage and limits

Live windows support uncompressed UTF-8 responses with `text/event-stream`, `application/x-ndjson`, `application/ndjson` or `application/jsonl`. For eligible responses of unknown length, All Apps and Proxy Listener can start passing the stream through as soon as the headers arrive. Buffered operations such as response breakpoints and rewrites keep their usual behavior. Local Project Sessions retain their existing buffering policy. In these cases data may appear only after the normal streaming threshold or on completion.

The engine tracks up to 64 live windows and coalesces updates. Each window covers at most the latest 32 KiB. The app keeps up to 4 MiB across exchanges and shows up to 400 records per view. When earlier bytes are missing, Mitten skips to a known record boundary. Live updates can be skipped under load. A notice identifies missing bytes or an unknown final count. When possible, the inspector verifies and recovers a missed ending from the stored body.

The live window stays in memory, separate from **Body** and **Raw**. It does not add data to search, replay, recordings, HAR exports or CLI grants. A recording can still contain the normal body preview and, if saved with bodies, the response itself. When opening retained response text, Stream can parse its first 64 KiB. Use **Body** or **Save Body…** for more of a stored response. Review event payloads for sensitive data before sharing.
