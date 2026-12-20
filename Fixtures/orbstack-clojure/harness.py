"""Plumbing the OrbStack and loopback proof runners share: subprocesses, waits, test certificates,
proxy credentials kept out of output, and raw proxy requests. Scenarios live in run.py and the
run_*.py runners.
"""

import base64
import http.client
import ipaddress
import json
from pathlib import Path
import socket
import ssl
import subprocess
import time
import uuid

FIXTURE = Path(__file__).resolve().parent
JARS = ("clojure/1.12.5", "spec.alpha/0.5.238", "core.specs.alpha/0.4.74")


def require(condition, detail):
    if not condition:
        raise RuntimeError(detail)


def invoke(args, **kwargs):
    return subprocess.run(args, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120, **kwargs)


def run(args, **kwargs):
    result = invoke(args, **kwargs)
    require(result.returncode == 0, f"{args[0]} failed ({result.returncode}): {result.stdout.strip()}")
    return result.stdout.strip()


def wait_for(check, detail, timeout=10):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = check()
        if value:
            return value
        time.sleep(0.1)
    raise RuntimeError(detail)


def reachable(endpoint):
    try:
        with socket.create_connection(endpoint, timeout=0.5):
            return True
    except OSError:
        return False


def stop(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=5)


def certificates(directory, origin_name="orders"):
    for issuer in ("origin-ca", "rogue-ca"):
        run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
             "-subj", f"/CN={issuer}", "-addext", "basicConstraints=critical,CA:TRUE",
             "-keyout", directory / f"{issuer}.key", "-out", directory / f"{issuer}.crt"])
    try:
        address = ipaddress.ip_address(origin_name)
    except ValueError:
        address = None
    wrong_name = "127.0.0.2" if address else "elsewhere"
    for leaf, name, issuer in (("valid", origin_name, "origin-ca"), ("wrong-name", wrong_name, "origin-ca"),
                               ("untrusted", origin_name, "rogue-ca")):
        key, csr, ext = (directory / f"{leaf}.{suffix}" for suffix in ("key", "csr", "ext"))
        san = f"IP:{name}" if address else f"DNS:{name}"
        if address and leaf == "valid":
            san += ",DNS:localhost"
        ext.write_text(f"subjectAltName={san}\nextendedKeyUsage=serverAuth\n")
        run(["openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", f"/CN={name}",
             "-keyout", key, "-out", csr])
        run(["openssl", "x509", "-req", "-in", csr, "-days", "2", "-set_serial", str(uuid.uuid4().int),
             "-CA", directory / f"{issuer}.crt", "-CAkey", directory / f"{issuer}.key",
             "-extfile", ext, "-out", directory / f"{leaf}.crt"])


def events(log, prefix=""):
    return [json.loads(line[len(prefix):]) for line in log.splitlines()
            if line.startswith(prefix or '{"event":')]


def safe_output(output, credentials):
    for user, token in credentials:
        raw = f"{user}:{token}".encode()
        if token in output or base64.b64encode(raw).decode() in output:
            raise RuntimeError("proof output contains a proxy credential")
    return output


def send_raw(connection, method, authority, token, *, user="worker", marker="rejected-raw", project=None):
    target = authority if method == "CONNECT" else f"http://{authority}/proof/{marker}"
    headers = [f"Host: {authority}", f"X-Request-Marker: {marker}"]
    if token is not None:
        value = base64.b64encode(f"{user}:{token}".encode()).decode()
        headers.append(f"Proxy-Authorization: Basic {value}")
    if project is not None:
        headers.append(f"X-Mitten-Project: {project}")
    request = "\r\n".join([f"{method} {target} HTTP/1.1", *headers, "", ""])
    connection.sendall(request.encode())
    with http.client.HTTPResponse(connection, method=method) as response:
        response.begin()
        return response.status


def raw_status(endpoint, method, authority, token, *, user="worker", capture_ca=None, tunneled=None,
               marker="rejected-raw", project=None):
    with socket.create_connection(endpoint, timeout=5) as connection:
        status = send_raw(connection, method, authority, token, user=user, marker=marker, project=project)
        if tunneled is None or status != 200:
            return status
        sni, host = tunneled
        context = ssl.create_default_context(cafile=capture_ca)
        with context.wrap_socket(connection, server_hostname=sni) as tls:
            tls.sendall(f"GET /proof/{marker} HTTP/1.1\r\nHost: {host}\r\nX-Request-Marker: {marker}\r\n\r\n".encode())
            with http.client.HTTPResponse(tls) as response:
                response.begin()
                return response.status
