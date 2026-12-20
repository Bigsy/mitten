#!/bin/bash
# Run on the capture guest: bash observe_capture_breaker.sh NEW_OUTPUT_DIR RUN_ID COMMAND [ARG ...]
# COMMAND should include the pre- and post-workload routed controls and the entire N-a8 workload.
# Independently verify every route and both controls against the same engine lease.
set -euo pipefail
output=$1
run=$2
shift 2
[[ "$run" =~ ^[a-zA-Z0-9-]+$ ]]
test "$#" -gt 0
test ! -e "$output"
mkdir "$output"
tag="mitten-a8-observe-$run"
provider=com.hedworth.Mitten.NetworkExtension
breaker='mitten: the engine failed three liveness checks in ten seconds; every app now connects directly'
predicate="eventMessage BEGINSWITH \"$tag \" OR (process == \"$provider\" AND ((subsystem == \"com.hedworth.Mitten\" AND category == \"extension\" AND eventMessage BEGINSWITH \"$breaker\") OR eventMessage CONTAINS[c] \"quarantined due to high logging volume\")) OR (process == \"logd\" AND (eventMessage CONTAINS[c] \"dropped\" OR eventMessage CONTAINS[c] \"lost\" OR eventMessage CONTAINS[c] \"quarantin\"))"
proc=$(/usr/bin/pgrep -fx "/Library/SystemExtensions/[^/]*/$provider.systemextension/Contents/MacOS/$provider")
/bin/ps -p "$proc" -o pid=,lstart=,command= > "$output/provider-before.txt"
/usr/bin/log stream --level default --unreliable --style ndjson --predicate "$predicate" > "$output/live.ndjson" 2> "$output/live.stderr" &
observer=$!
finish() { kill -TERM "$observer" 2>/dev/null || true; wait "$observer" 2>/dev/null || true; }
trap finish EXIT
wait_marker() {
    local phase=$1
    for tick in $(seq 1 24); do
        kill -0 "$observer" || return 1
        if /usr/bin/grep -qF "$tag $phase" "$output/live.ndjson"; then return 0; fi
        /usr/bin/logger -p user.notice "$tag $phase"
        sleep .25
    done
    return 1
}
wait_marker ready
begin=$(/bin/date '+%Y-%m-%d %H:%M:%S')
/usr/bin/logger -p user.notice "$tag workload-start"
result=0
"$@" || result=$?
wait_marker workload-complete
# Add one second so the persisted query includes the complete final second.
sleep 1
end=$(/bin/date '+%Y-%m-%d %H:%M:%S')
/usr/bin/log show --start "$begin" --end "$end" --style ndjson --predicate "$predicate" > "$output/persisted.ndjson"
/bin/ps -p "$proc" -o pid=,lstart=,command= > "$output/provider-after.txt"
cmp "$output/provider-before.txt" "$output/provider-after.txt"
/usr/bin/python3 -B - "$output" "$tag" <<'PYTHON'
import json
import sys
from pathlib import Path

output = Path(sys.argv[1])
tag = sys.argv[2]
problems = []
for file in ("live.ndjson", "persisted.ndjson"):
    text = (output / file).read_text()
    messages = set()
    for line in text.splitlines():
        if not line.strip() or line.startswith("Filtering the log data using"):
            continue
        try:
            row = json.loads(line)
        except ValueError:
            problems.append(file + ": unexpected non-JSON monitor output")
            continue
        message = row.get("eventMessage", row.get("composedMessage", ""))
        messages.add(message)
        folded = message.lower()
        loss_event = row.get("eventType") in ("lossEvent", "logLossEvent") or row.get("unreliable") is True
        if loss_event or any(
            guard in folded for guard in (
                "the engine failed three liveness checks", "quarantined due to high logging volume", "dropped", "lost"
            )
        ):
            problems.append(file + ": " + message)
    expected = ["workload-start", "workload-complete"]
    if file == "live.ndjson":
        expected.insert(0, "ready")
    for phase in expected:
        if f"{tag} {phase}" not in messages:
            problems.append(f"{file}: missing {phase} canary")
if (output / "live.stderr").read_text().strip():
    problems.append("live.stderr contains observer output")
if problems:
    print("\n".join(problems), file=sys.stderr)
    sys.exit(2)
PYTHON
printf 'Log observer bracketed %s to %s on provider PID %s. Verify all routes in the same lease separately.\n' "$begin" "$end" "$proc"
exit "$result"
