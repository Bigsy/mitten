"""Send one controlled HTTPS Parcel order using a direct or Mitten Loopback route."""

import argparse
import json
import os
from pathlib import Path
import re
import stat
import subprocess

from traffic import HEADER, MAX_ORDER_DELAY_MS, RUN_HEADER

MAX_CONFIG_BYTES = 16 * 1024


def loopback_settings(path, origin):
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(descriptor, "rb") as source:
        info = os.fstat(source.fileno())
        if not stat.S_ISREG(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o600 or info.st_uid != os.getuid():
            raise ValueError("client file permissions")
        data = source.read(MAX_CONFIG_BYTES + 1)
    if len(data) > MAX_CONFIG_BYTES:
        raise ValueError("client configuration size")
    settings = json.loads(data)
    port = settings["proxyPort"]
    if (settings["version"] != 1 or settings["proxyHost"] != "127.0.0.1" or settings["username"] != "mitten"
            or type(port) is not int or not 1 <= port <= 65535
            or not re.fullmatch(r"[0-9a-f]{64}", settings["password"])
            or not isinstance(settings["origins"], list) or origin not in settings["origins"]):
        raise ValueError("client configuration")
    return port, settings["password"], settings["captureCA"]


def curl_config(options):
    # --disable is argv[1], so no ~/.curlrc can modify the transfer.
    lines = ["silent", "http1.1", "no-location", "connect-timeout = 4", "max-time = 16"]

    def add(name, value):
        if any(ord(char) < 32 or ord(char) == 127 for char in value):
            raise ValueError("curl config value")
        escaped = value.replace("\\", "\\\\").replace('"', '\\"')
        lines.append(f'{name} = "{escaped}"')

    if options.client_config:
        port, password, ca = loopback_settings(options.client_config, options.origin)
        add("proxy", f"http://127.0.0.1:{port}")
        lines.extend(["proxy-basic", "proxytunnel"])
        add("proxy-user", f"mitten:{password}")
        add("noproxy", "")
    else:
        ca = options.origin_ca
        add("proxy", "")
        add("noproxy", "*")

    if not isinstance(ca, str) or not Path(ca).is_absolute() or not Path(ca).is_file():
        raise ValueError("public CA path")
    add("cacert", ca)
    add("header", "Content-Type: application/json")
    add("header", f"{HEADER}: {options.proof_id}")
    if options.run_marker:
        add("header", f"{RUN_HEADER}: {options.run_marker}")
    add("data-binary", json.dumps({"quantity": options.quantity}, separators=(",", ":")))
    add("url", f"{options.origin}/v1/orders?delayMs={options.delay_ms}")
    add("output", os.devnull)
    add("write-out", "%{http_code}")
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    route = parser.add_mutually_exclusive_group(required=True)
    route.add_argument("--client-config", type=Path, help="private Loopback client.json from Session Details")
    route.add_argument("--origin-ca", help="absolute path to the public Parcel certificate for a direct request")
    parser.add_argument("--run-marker", help="explicit X-Mitten-Run UUID from runs begin")
    parser.add_argument("--quantity", type=int, choices=(0, 1), required=True)
    parser.add_argument("--delay-ms", type=int, default=0, help="response delay when the origin uses --marked-runs")
    parser.add_argument("origin", help="exact https://127.0.0.1:PORT origin")
    parser.add_argument("proof_id", help="unique X-Mitten-Test value for matching the Parcel receipt")
    options = parser.parse_args()
    match = re.fullmatch(r"https://127\.0\.0\.1:([1-9][0-9]{0,4})", options.origin)
    if not match or int(match[1]) > 65535:
        parser.error("use the exact HTTPS loopback origin, including its port")
    if not re.fullmatch(r"[a-zA-Z0-9_-]{1,80}", options.proof_id):
        parser.error("proof ID must contain 1–80 letters, digits, underscores or hyphens")
    if options.run_marker is not None and not re.fullmatch(
            r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", options.run_marker):
        parser.error("use the UUID marker returned by runs begin, or omit --run-marker for an unmarked request")
    if not 0 <= options.delay_ms <= MAX_ORDER_DELAY_MS:
        parser.error(f"delay must be between 0 and {MAX_ORDER_DELAY_MS} milliseconds")

    try:
        config = curl_config(options)
    except (OSError, ValueError, TypeError, KeyError):
        parser.error("use the active Loopback client.json and exact configured origin, or the public origin CA for direct routing")
    try:
        # A sterile child environment also clears proxy/CA overrides and TLS key logging.
        result = subprocess.run(["/usr/bin/curl", "--disable", "--config", "-"], input=config, text=True,
                                env={"LC_ALL": "C"}, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    except OSError:
        parser.exit(1, "Could not start /usr/bin/curl.\n")
    status = int(result.stdout) if re.fullmatch(r"[1-5][0-9]{2}", result.stdout) else None
    print(json.dumps({"proofID": options.proof_id, "status": status, "curlExit": result.returncode}))
    if result.returncode:
        return result.returncode if result.returncode > 0 else 128 - result.returncode
    return 0 if status == (422 if options.quantity == 0 else 201) else 1


if __name__ == "__main__":
    raise SystemExit(main())
