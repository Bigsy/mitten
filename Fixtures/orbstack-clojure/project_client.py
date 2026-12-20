#!/usr/bin/env python3
"""Run the opt-in Clojure client with Mitten's published Local Project Session JSON."""

import argparse
import json
import os
from pathlib import Path
import re
import stat
import subprocess
from urllib.parse import urlsplit


FIXTURE = Path(__file__).resolve().parent
BODY_METHODS = ("POST", "PUT", "PATCH")
FORM_TYPE = "application/x-www-form-urlencoded"
BINARY_TYPE = "application/octet-stream"
BINARY_PATTERN = bytes.fromhex("00 ff c3 28 0d 0a 80 fe 41 00 f5 5a 7f 01 42 00")
BINARY_REPLY = b'{"result":"binary received"}'
BINARY_RECEIPT = "synthetic-binary-receipt"
BODY_CONTENT_TYPES = ("application/json", "application/edn", FORM_TYPE, BINARY_TYPE)
FORM_AUTHORIZATION = "Bearer synthetic-form-application"
FORM_BODY = (b"item=caf%C3%A9+%E2%98%95&item=&client_assertion=synthetic-form-flat"
             b"&oauth%5Bclient_assertion%5D=synthetic-form-nested&item=%2B%26")
REDACTED_FORM_BODY = (b"item=caf%C3%A9+%E2%98%95&item=&client_assertion=%5BREDACTED%5D"
                      b"&oauth%5Bclient_assertion%5D=%5BREDACTED%5D&item=%2B%26")


def read_configuration(path):
    with path.open() as file:
        if stat.S_IMODE(os.fstat(file.fileno()).st_mode) != 0o600:
            raise ValueError("Mitten's client configuration must be private")
        settings = json.load(file)
    if (settings["version"] != 1 or settings["proxyHost"] not in ("127.0.0.1", "host.docker.internal") or settings["username"] != "mitten"
            or type(settings["proxyPort"]) is not int or not 0 < settings["proxyPort"] <= 65535
            or not re.fullmatch(r"[0-9a-f]{64}", settings["password"])):
        raise ValueError("Unrecognized Mitten client configuration")
    return settings


def command(java, classpath, scheme, marker, origin_port, *, origin_host="127.0.0.1",
            settings=None, trusted_ca=None, client_path=FIXTURE / "client.clj", body_file=None,
            method=None, content_type=None, prime_marker=None):
    host, port, username = "", "", ""
    args = [str(java), "-Dclojure.main.report=stderr"]
    if method == "DELETE":
        if body_file is not None or content_type is not None:
            raise ValueError("DELETE is bodyless")
        args += ["-Djdk.httpclient.disableRetryConnect=true", "-Djdk.httpclient.enableAllMethodRetry=false"]
    if settings is not None:
        if f"{scheme}://{origin_host}:{origin_port}" not in settings["origins"]:
            raise ValueError("The requested origin is outside this Mitten session")
        host, port, username = settings["proxyHost"], str(settings["proxyPort"]), settings["username"]
        if scheme == "https":
            args.append("-Djdk.http.auth.tunneling.disabledSchemes=")
        if scheme == "https" and trusted_ca is None:
            trusted_ca = settings.get("captureCA")
    ca = str(trusted_ca) if trusted_ca is not None else ""
    args += ["-cp", classpath, "clojure.main", str(client_path)]
    args += [scheme, marker, ca, host, port, origin_host, str(origin_port), username]
    if method == "DELETE":
        args += ["", "DELETE", "", prime_marker or ""]
    elif body_file is not None:
        args += [str(body_file), method or "POST", content_type or "application/json"]
    return args


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("configuration", type=Path)
    parser.add_argument("origin", help="An approved origin URI, including its port")
    parser.add_argument("marker", help="Marker for the controlled /proof/<marker> endpoint")
    parser.add_argument("--java", required=True, type=Path)
    parser.add_argument("--classpath", required=True, help="Clojure 1.12.5 and its dependent jars")
    parser.add_argument("--public-capture-ca", type=Path, help="Copy of the public capture CA inside the elected Compose service")
    parser.add_argument("--body-file", type=Path, help="Send these exact bytes with a fixed length (defaults to JSON POST)")
    parser.add_argument("--method", choices=(*BODY_METHODS, "DELETE"),
                        help="Select an upload method for --body-file, or send a bodyless DELETE")
    parser.add_argument("--content-type", choices=BODY_CONTENT_TYPES, help="Select the media type for --body-file")
    options = parser.parse_args()
    if options.method == "DELETE" and options.body_file is not None:
        parser.error("--method DELETE cannot be combined with --body-file")
    if options.method in BODY_METHODS and options.body_file is None:
        parser.error("--method requires --body-file")
    if options.content_type is not None and options.body_file is None:
        parser.error("--content-type requires --body-file")
    try:
        settings = read_configuration(options.configuration)
    except FileNotFoundError:
        parser.error("Client configuration file not found. In an active Local Project Session, choose Session Details → "
                     "Reveal Client Configuration. For Compose, replace the service's JSON copy and its public capture CA for HTTPS.")
    uri = urlsplit(options.origin)
    if (options.origin not in settings["origins"] or uri.scheme not in ("http", "https") or not uri.hostname or not uri.port
            or not re.fullmatch(r"[A-Za-z0-9-]+", options.marker)):
        parser.error("Use a listed origin and an alphanumeric marker")
    if settings["proxyHost"] == "127.0.0.1" and uri.hostname != "127.0.0.1":
        parser.error("A loopback session requires a loopback origin")
    if settings["proxyHost"] == "host.docker.internal" and uri.scheme == "https" and options.public_capture_ca is None:
        parser.error("Provide --public-capture-ca with the CA copy inside the selected service")
    args = command(options.java, options.classpath, uri.scheme, options.marker, uri.port, origin_host=uri.hostname,
                   settings=settings, trusted_ca=options.public_capture_ca, body_file=options.body_file, method=options.method,
                   content_type=options.content_type)
    raise SystemExit(subprocess.run(args, input=(settings["password"] + "\n").encode()).returncode)


if __name__ == "__main__":
    main()
