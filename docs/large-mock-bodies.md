# Large Map Local bodies

## Body contract

Mock This Response seeds from the complete response, including the existing
explicit empty case. Use the complete-body reader and lease its source until the
draft has its own copy. A preview can stand in only if the existing preview
validation proves that it contains the whole empty or identity UTF-8 body.
Row eviction after the draft opens must leave the draft usable.

Decode content codings with `BodyDecoder`. Require an authenticated complete
source and `.complete` at the decoder. Refuse missing, released, incomplete,
corrupt or unsupported input with a specific reason. Treat a decoder work-limit
exit as its own failure. At the exact size limit still require the decoder to
finish, including its trailer. Reject `.capped` even if the prefix looks valid.

| Decoded representation | Maximum | Editor |
| --- | ---: | --- |
| Complete UTF-8 text eligible for editing | 4 MiB inclusive | Edit as text |
| Larger UTF-8 text, binary, or another charset | 16 MiB inclusive | Keep the decoded bytes read-only |

Use the existing text media and charset checks. Require strict UTF-8 for the
editable path and keep ASCII declarations compatible with the edited bytes.
For read-only bodies keep the captured Content-Type, including its charset, and
allow changes to the match, status and other permitted headers. Never transcode
read-only bytes. Strip the original Content-Encoding and managed length and
connection headers. The response uses identity bytes and transport-computed
length. Preserve existing header validation and repeated headers. A nonempty
body is invalid for an exact HEAD match or a 204, 205 or 304 reply. A pattern
with a nonempty body is ineligible for HEAD, as in the current selector.

## App-owned saved storage

Use `Application Support/Mitten/Rules/` under the existing private support
root. The snapshot is `rules.v2.json`. Every mock body is either empty or
an immutable blob in `Rules/Bodies/`. Persist its random UUID, decoded byte
count, SHA-256 and editable/read-only mode with the rule. Bind the blob to the
safe, canonical UUID filename using the existing chunked AES-256-GCM format and
its per-file derived key. SHA-256 and length check the metadata against the
authenticated plaintext. Keep rule IDs, order, match, scope, destinations and
breakpoint actions. Every rule starts disabled on app relaunch.

Create a random 256-bit master key as a generic password in the user's macOS
login Keychain. Use a Mitten-specific service and account and a Keychain ACL
restricted to the signed app's stable designated requirement. Do not allow all
applications or put the key in defaults, on disk beside the store, or in the
engine. Check that the signed app has access and that the engine cannot
read it. Debug and unit tests inject an isolated test store and key provider.
Provision the first key under the store lock if the Keychain item is absent,
the authoritative snapshot requires no existing key and there are no encrypted
blobs. This covers a fresh store and a v2 snapshot containing only metadata and
empty bodies if a key has never been provisioned. Record that the store uses a key in v2 when first committing
encrypted bodies and retain that marker after deleting the last body. If a crash
leaves a Keychain item before the first v2 body commit, reuse the item and sweep
abandoned staging before retrying. A missing key for a store that already uses
one, or a locked Keychain, is a storage error. Preserve affected rules and blobs
for retry and read their metadata without the key so the user can see them.

Use 0700 directories, 0600 files and directory-relative opens. Reject unsafe
names, symlinks, non-regular files, wrong owners and sizes outside the expected
encrypted length. Use randomized salts, exclusive staging and final-component
no-follow checks. Exclude the rules tree from Spotlight and Time Machine.
Logs and errors carry a rule ID or category and size. They carry no payload or
key material. Access to the signed app's memory or to the user's unlocked app
session is outside this at-rest protection.

Serialize writers and sweeps with a store lock. Read or compare the current
snapshot under that lock before committing a draft so a second app process
cannot overwrite a newer edit or resurrect a removed rule. Hold a shared store
lock through each bounded durable read so the sweep cannot unlink its file or
reuse its storage while that read is active. Give each open draft a private
`Rules/Staging/<draft UUID>/` and hold an exclusive owner-file lock for the
draft's lifetime. Create the directory, acquire its owner lock, and reserve its
budget under the store lock. Keep that reservation charged while the editor is
open. A sweep holds the store lock and removes only draft directories whose
owner lock it can take without waiting. Writers can still commit while another
process has a draft open. Cancellation releases and removes staging under the
same store lock.

1. Reserve storage. Stream the whole decoded draft into private encrypted
   staging, validating completion, digest and size. Reuse the old blob for a
   metadata-only edit. Install and sync each final blob, then sync the
   `Rules/Bodies/` directory before writing metadata that references it. When
   creating directories on first use, sync their parents as well. If a sync
   fails before metadata replacement, report the failed save and keep the
   prior snapshot authoritative.
2. Write and sync replacement metadata, then rename it atomically and sync the
   parent directory. The metadata commit is the durable point for edits and
   deletes. Only then remove superseded, unreferenced blobs. If the rename
   succeeded but the sync failed, report the uncertain save, keep both sets of
   blobs and block writes and sweeps until the store is reread and synced.
3. Under the store lock on startup or before a new transaction, validate the
   authoritative snapshot before sweeping. Check owner locks before removing
   abandoned staging. Remove final blobs absent from the snapshot and retain
   referenced blobs even when they fail validation. Show an affected rule as
   unavailable. Let the user repair or delete it without losing other rules.

The document version depends on which rule features are in use. Mitten reads `rules.v2.json` and reports a storage error for a damaged or unsupported document.

## App and engine publication

Publish to a separate `MockBodies/<run UUID>/` under the private per-user
temporary root. The app owns its creation and cleanup. Both app and engine hold
shared locks on the per-run owner file for their use of this directory. Create
the directory and lock under a root lock before making the run visible. A sweep
requires the root lock and an exclusive lock on the run's owner file so it can
remove an abandoned run without touching a live one. Derive a mock-run key from
the ephemeral presentation key using an HKDF-SHA256 label dedicated to mock
publication and the run UUID. Share the presentation key over the existing
engine startup pipe. The production app and engine both verify the run root's
ownership. Missing run storage or key is a visible publication error for
nonempty bodies.

Keep the existing control protocol and use a `bodyFile` member in place of
`body` for nonempty saved mocks. Its value has `name` (canonical fresh UUID),
`bytes` (decoded length), `sha256` (lowercase hexadecimal) and `mode`
(`editable` or `readOnly`). Empty bodies retain `body: ""`. The engine's inline
parser still accepts a `body` within its original 64 KiB cap. The app sends
file references for every nonempty saved mock. The engine opens each filename
relative to its run descriptor.
File UUIDs, keys and formats in this exchange have no dependency on the durable
Keychain or on a capture row. Reuse the Python verifying reader's format and
checks. Refactor its whole-file read into a bounded chunk reader for this caller.

1. Freeze the eligible next set, exact policy revision and app/port/code binding
   evidence. Check rule count and actual encoded frame size with the reserved
   file names before staging. Transfer each durable blob as authenticated chunks,
   verify its length and SHA-256, and re-encrypt the same decoded bytes under
   the run key. Install immutable files before sending the frame. A single
   publication holds its staging reservation. A newer save queues the latest
   intent instead of racing the outstanding command.
2. Verify the entire replacement off the engine event loop, one file at a
   time. Validate the file metadata, final authentication, length, SHA-256,
   aggregate budget and status/method/header rules before admitting a candidate.
   Keep validated bodies as immutable byte buffers. Recheck the revision,
   binding and run state on the loop immediately before swapping the complete
   set, then acknowledge. Keep breakpoint actions and existing held-flow
   semantics in that same publication. Never trust a file or a previously
   captured destination to grant interception. Preserve current signed-app
   approval, localhost port and per-request `X-Mitten-Allow-Mock: 1`, exact and
   pattern priority, and saved order. A matching mock can reply with the origin
   offline without doing file I/O on the request path.
3. An accepted reply confirms the exact snapshot sent, including the blob
   version if a newer edit already exists. Release the staging files after
   acknowledgement because the engine closed its file readers before replying.
   Explicit rejection or a known unsent frame keeps the prior active set and
   allows the attempt's files to be deleted. Keep the durable edits and show the
   discrepancy with the prior active set, including a deletion that still needs
   to take effect. Offer retry or Stop. If it is unclear whether the engine
   accepted the frame, show unconfirmed status, fence the run and use the
   existing stop/recovery path. Keep the staging files until the engine exits.
   Publish only the current desired set in the replacement run after the policy
   is confirmed. An app relaunch still requires re-enabling saved rules.

Committed revocations immediately fence the affected scope for new requests and
release its active rule references. An in-flight candidate with a stale policy
revision cannot commit, and a late acknowledgement cannot restore revoked
status in the UI. An already-started response owns its immutable bytes until
completion or cancellation. Stop, window close or disconnect cancels candidate
admission and stops applying rules. Normal shutdown removes the run directory
after engine exit. Crash recovery sweeps unlocked runs before reserving space.

## Budgets

Sizes below are binary units. Count ciphertext and staging against disk limits,
and decoded bytes against activation and editor limits. Reserve capacity before
writing or allocating. Leave at least 2 GiB free on the writing volume, as the
capture spool does, and handle disk-full failures without replacing the current
snapshot or live set.

| Resource | Limit and enforcement |
| --- | --- |
| Saved rules and control frame | 64 saved rules and 512 KiB actual encoded command, including framing. Metadata can hit the frame ceiling even though bodies use files. |
| Durable bodies | 256 MiB of referenced encrypted blobs, 288 MiB total including staging and abandoned blobs. |
| Durable metadata | 40 MiB per v2 snapshot, including JSON escaping. At most two v2 snapshots during replacement. |
| Run files | 65 MiB encrypted per run and 130 MiB per user, including staging and orphaned directories until sweep. Root lock serializes reservations across runs. |
| Decode work | One draft or transcode job per app process. At most the existing 64 MiB kept wire input, 16 MiB final decoder output, and 17 MiB between stacked stages. Reuse the existing two-stage and zstd-window limits. Stage encrypted chunks as they arrive, with at most one 4 MiB UTF-8 source buffer for one body editor. Keep the draft's temporary encrypted body in the durable staging budget. |
| Engine publication | At most 64 MiB decoded per live set and 64 MiB for one candidate, including inline bodies. Check declared lengths before reads and enforce them as bytes arrive. Allow one additional 16 MiB assembly buffer plus bounded chunk scratch for the current file. Refuse a second concurrent publication. |
| Engine replies | At most 32 MiB of decoded file-backed payload across outstanding replies. Reserve per reply, even for a shared buffer, before assigning the response. Keep the reservation through downstream send completion or stream cancellation, including queued HTTP/2 data and retired revisions. On exhaustion give the matching request a small local 503 and send a `mockReplyCapacity` diagnostic. Do not retry the origin in that case. |

Check that the pinned engine sends file-backed replies in bounded chunks with
transport backpressure. Charge any retained response or output copies against
the reply budget. The `response` addon hook runs before transport completion and
cannot release that reservation. Cover slow clients, reset, disconnect, set
replacement and Stop in the pinned-engine tests. Check that memory plateaus at
the configured limits and reservations return to zero after termination. Surface
budget failures for saving, preparing, or enabling a rule without dropping other
saved rules or serving a body prefix.

## Fixtures and follow-up checks

Run the standalone fixture generator from the checkout. It takes a directory
that does not yet exist and checks the generated data before returning.

```sh
fixture_dir=$(mktemp -d)
python3 -B Tests/large_mock_fixtures/fixtures.py generate "$fixture_dir/first"
python3 -B Tests/large_mock_fixtures/fixtures.py generate "$fixture_dir/second"
diff -r "$fixture_dir/first" "$fixture_dir/second"
python3 -B Tests/large_mock_fixtures/fixtures.py check "$fixture_dir/first"
python3 -B -m unittest discover -s Tests/large_mock_fixtures -t Tests
```

`manifest.json` records case names, filenames, request markers, content types
and codings, expected outcomes, and length and SHA-256 for wire and decoded
bytes where available. `tooLarge` has a decoded digest as a test oracle. Error
cases leave `decoded` null. For these cases the verifier checks the fixed wire
recipe as well as the decoded failure so changing the body and its manifest
together cannot substitute a different error fixture. The generator uses a
fixed SHAKE-256 seed per noise case and fixed gzip metadata. For byte-for-byte
gzip comparisons across hosts use the same zlib runtime version. The decoded
fixture bytes are independent of zlib's compression decisions. Keep the
generated directory outside Git.

The [mock origin harness](../Tests/mock_origin.py) reads the wire reply
from the manifest and puts its marker in both the query and `X-Mitten-Test`
header. Use the case's decoded length and SHA-256 to compare the full mock
response. Check identity response headers and origin request counts. Cover the
one-byte boundaries on both sides, text becoming read-only, the incompressible
gzip body whose wire length exceeds 16 MiB yet decodes to exactly 16 MiB, and
the compressible binary whose small wire length decodes one byte over the cap.
Also cover unsupported, corrupt and truncated codings, incomplete captures, a
missing or tampered durable or run file, and HEAD and empty statuses.

Test interruption after key creation, loss of an
unsynced blob directory entry, and crashes at each metadata commit stage. Open a draft in one process, sweep from
a second process and verify that the draft survives. Exit its owner and ensure
the next sweep can reclaim its reservation. Also check Keychain loss, two writers, row eviction, failed or lost
activation acknowledgement, revocation during admission, concurrent replies,
frame and storage ceilings, and cleanup after both processes exit. Repeat the
existing HTTP and HTTPS isolation and offline cases with file-backed replies.
In the signed Parcel check, save a binary rule, quit and relaunch,
confirm that it is disabled, then enable it with the origin offline. Match the
full response digest and length and record the request markers.
