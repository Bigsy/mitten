#!/usr/bin/env python3
"""Join one CaptureLoad run to the controlled origin and signed-provider flow counters."""
import argparse
from collections import defaultdict
import json
from pathlib import Path
import re


PROVIDER_CLOSE = re.compile(r"mitten flow ([0-9a-f-]+) closed sent=(\d+) received=(\d+)")


def jsonl(path):
    return [json.loads(line) for line in Path(path).read_text().splitlines()]


def unique(records, key, explanation):
    indexed = {}
    for row in records:
        value = row[key]
        if value in indexed:
            raise ValueError(f"{explanation}: duplicate {value}")
        indexed[value] = row
    return indexed


def verify(clients, origin, trace, closes, *, prefix, count, routing, limit_ms=None, fresh=False):
    clients = unique([row for row in clients if row["marker"].startswith(prefix)], "marker", "client")
    expected = {f"{prefix}{index}" for index in range(count)}
    if clients.keys() != expected:
        raise ValueError(f"client marker set differs: {len(clients.keys() ^ expected)} missing or extra")
    requests = unique([row for row in origin if row["event"] == "request" and row.get("marker") in expected],
                      "marker", "origin")
    connections = unique([row for row in origin if row["event"] == "open"], "conn", "origin connection")
    routes = defaultdict(dict)
    for event in trace:
        endpoint = event.get("upstreamLocal")
        if endpoint is not None:
            port = int(endpoint.rsplit(":", 1)[1])
            routes[port][event["providerFlowID"]] = event
    sessions = set()
    provider_flows = set()
    for marker, client in clients.items():
        request = requests.get(marker)
        if client.get("error") or client.get("status") != 200 or request is None or request.get("error"):
            raise ValueError(f"{marker}: origin or client did not complete")
        if limit_ms is not None and client["ms"] > limit_ms:
            raise ValueError(f"{marker}: exceeded {limit_ms} ms")
        if request.get("sha256") and request["sha256"] != client.get("sha256"):
            raise ValueError(f"{marker}: body digest differs")
        if fresh and client.get("reusedConnection") is not False:
            raise ValueError(f"{marker}: transaction did not establish a fresh connection")
        port = connections[request["conn"]]["sourcePort"]
        if routing == "direct":
            if client.get("localPort") != port or routes.get(port):
                raise ValueError(f"{marker}: direct port did not match, or a routed connection was recorded")
            continue
        if client.get("localPort") is None or client["localPort"] == port:
            raise ValueError(f"{marker}: expected separate app and engine sockets")
        route = list(routes.get(port, {}).values())
        if len(route) != 1:
            raise ValueError(f"{marker}: origin port {port} did not match exactly one provider flow")
        event = route[0]
        flow = event["providerFlowID"]
        sessions.add(event["sessionID"])
        provider_flows.add(flow)
        if routing == "tunnel":
            if event["type"] != "tunnel" or event.get("state") != "closed":
                raise ValueError(f"{marker}: engine did not record a closed tunnel")
            if closes.get(flow) != (event.get("sent"), event.get("received")):
                raise ValueError(f"{marker}: engine and provider byte counters differ for {flow}")
        elif event["type"] not in ("request", "response") or event.get("marker") != marker:
            # A reused upstream connection can carry multiple HTTP requests.
            if not any(item["type"] in ("request", "response") and item.get("marker") == marker
                       and item["providerFlowID"] == flow for item in trace):
                raise ValueError(f"{marker}: no decrypted request on provider flow {flow}")
    if routing != "direct" and len(sessions) != 1:
        raise ValueError(f"expected one uninterrupted lease, got {sorted(sessions)}")
    if fresh and (len({r["conn"] for r in requests.values()}) != count
                  or (routing != "direct" and len(provider_flows) != count)):
        raise ValueError("a fresh marker reused an origin or provider connection")
    return {"requests": count, "lease": next(iter(sessions), None), "providerFlows": len(provider_flows),
            "maxMS": max(row["ms"] for row in clients.values())}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--client", required=True)
    parser.add_argument("--origin", required=True)
    parser.add_argument("--trace", required=True)
    parser.add_argument("--provider-log", required=True)
    parser.add_argument("--prefix", required=True, help="the full run and phase prefix, including the final hyphen")
    parser.add_argument("--count", type=int, required=True)
    parser.add_argument("--routing", choices=("direct", "tunnel", "intercepted"), required=True)
    parser.add_argument("--limit-ms", type=float)
    parser.add_argument("--fresh", action="store_true")
    args = parser.parse_args()
    if args.count <= 0:
        parser.error("--count must be positive")
    counters = {flow: (int(sent), int(received))
                for flow, sent, received in PROVIDER_CLOSE.findall(Path(args.provider_log).read_text())}
    try:
        print(json.dumps(verify(jsonl(args.client), jsonl(args.origin), jsonl(args.trace), counters,
                                prefix=args.prefix, count=args.count, routing=args.routing,
                                limit_ms=args.limit_ms, fresh=args.fresh), sort_keys=True))
    except ValueError as error:
        raise SystemExit(str(error)) from None


if __name__ == "__main__":
    main()
