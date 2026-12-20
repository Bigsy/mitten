"""Exercise the bundled client run through a disposable protected Parcel listener."""

import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
import errno
import hashlib
import hmac
import json
import os
from pathlib import Path
import secrets
import selectors
import shutil
import signal
import socket
import ssl
import subprocess
import sys
import time
from urllib.parse import urlsplit
from uuid import UUID, uuid4

from beta_listener_smoke import one_receipt, receipts, require
from client_setup_parcel import NODE_SCRIPT, curl_order, marked, parcel_fixture
from control_origin import NORMAL
from listener_origin import private_json
from origin_helpers import fixture_root, policy, poll_until, stop

# Popen starts a new session. Give that session its own /dev/tty and leave all
# three standard streams separate. This runs after exec, outside the threaded
# fixture process that reads engine events.
ATTACH_TTY = """
import fcntl, os, sys, termios
slave = int(sys.argv[1])
fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
os.close(slave)
os.execv(sys.argv[2], sys.argv[2:])
"""

LIFECYCLE_SCRIPT = """
import { spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, renameSync, writeFileSync } from 'node:fs';
import { setTimeout as sleep } from 'node:timers/promises';

const [ready, behavior, release, origin, marker] = process.argv.slice(2);
const proxy = new URL(process.env.HTTPS_PROXY);
if ('MITTEN_GRANT' in process.env || proxy.hostname !== '127.0.0.1' || !proxy.port) process.exit(99);
const hashes = [proxy.username, proxy.password].map(value =>
    createHash('sha256').update(decodeURIComponent(value)).digest('hex'));
const member = behavior === 'crash' ? spawn('/bin/sleep', ['30'], { stdio: 'ignore' }) : undefined;
writeFileSync(`${ready}.pending`, JSON.stringify({
    pid: process.pid, supervisor: process.ppid, member: member?.pid, port: Number(proxy.port), hashes,
}), { flag: 'wx', mode: 0o600 });
renameSync(`${ready}.pending`, ready);
// Self-terminate if the fixture itself is interrupted before reaping this child.
if (behavior === 'stall' || behavior === 'crash') setTimeout(() => process.exit(99), 30000);
else if (behavior === 'survive') {
    for (let count = 0; count < 150 && !existsSync(release); count++) await sleep(100);
    if (!existsSync(release)) process.exit(99);
    const response = await fetch(new URL('/v1/orders', origin), {
        method: 'POST', headers: { 'Content-Type': 'application/json', 'X-Mitten-Test': marker },
        body: JSON.stringify({ quantity: 1 }), redirect: 'error', signal: AbortSignal.timeout(6000),
    });
    await response.arrayBuffer();
    if (response.status !== 201 || response.headers.get('X-Mitten-Test') !== marker) process.exit(99);
} else process.exitCode = 23;
"""

APPROVE_PROMPT = b"Type RUN to approve: "
PASSWORD_PROMPT = b"Listener password: "


def setup_reply(parcel, scope, runtime):
    certificate = ssl.PEM_cert_to_DER_cert(parcel.capture_ca.read_text())
    return dict(version=1, scope=scope, clientSetup=dict(
        origin=parcel.origin, runtime=runtime, port=parcel.port, requiresPassword=True,
        publicCASHA256=hashlib.sha256(certificate).hexdigest().upper()))


class ObservedOrder:
    """Simulated app peer for one real order. Native tests cover the app's own matcher."""
    def __init__(self, parcel, expected):
        self.parcel = parcel
        self.expected = expected
        self.marker = str(uuid4()).upper()
        self.run_id = None

    def respond(self, request, plan, reply):
        if request["action"] == "clientSetupObserve":
            run_id = request["runID"]
            require(self.run_id is None and str(UUID(run_id)).upper() == run_id and
                    request == dict(plan, action="clientSetupObserve", runID=run_id), "bad registration")
            self.run_id = run_id
            return dict(reply, clientMarker=self.marker)
        require(self.run_id and request == dict(version=1, action="clientCheck", ids=[], limit=20, runID=self.run_id),
                "unexpected observation request")
        events = [e for e in self.parcel.app.seen() if e.get("clientRunMarker") == self.marker]
        result = dict(id=self.run_id, state="pending" if events else "unobserved")
        for event in events:
            require(event.get("destination") == urlsplit(self.parcel.origin).netloc and
                    event.get("source") == "proxyListener", "marked exchange outside the listener origin")
            if event["type"] == "response":
                result.update(state="decoded", status=event["status"], mocked=False, mapped=False, streamed=False)
        return dict(reply, clientCheck=result)

    def verify(self, wrapper, environment, listener, key, reply, streams):
        require(self.run_id and json.loads(streams["stdout"])["clientRun"]["id"] == self.run_id,
                "observation and run IDs differed")
        self.parcel.app.wait(lambda e: e.get("clientRunMarker") == self.marker and e["type"] == "response")
        events = [e for e in self.parcel.app.seen() if e.get("clientRunMarker") == self.marker]
        require([e["type"] for e in events] == ["request", "response"] and
                events[0]["flowID"] == events[1]["flowID"], "expected one marked engine request and response")
        require(all(name.lower() != "x-mitten-client-run" for name, _ in events[0]["request"]["headers"]),
                "relay header appeared inside HTTPS")
        listener.settimeout(5)
        args = [wrapper, "client", "check", "--run", self.run_id, "--json"]
        with subprocess.Popen(args, env=environment, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as process:
            try:
                serve_setup(listener, key, reply, expired=False, observation=self)
                output, errors = process.communicate(timeout=5)
            finally:
                stop(process)
            require(process.returncode == 0 and not errors, "client check failed")
        result = dict(id=self.run_id, origin=self.parcel.origin, runtime=reply["clientSetup"]["runtime"],
                      state="decoded", status=self.expected, mocked=False, mapped=False, streamed=False)
        require(json.loads(output) == dict(version=1, scope=reply["scope"], rows=[], truncated=False, clientCheck=result),
                "unexpected client check evidence")
        require(all(self.marker.encode() not in data for data in [output, *streams.values()]),
                "private correlation marker reached the terminal")


def serve_setup(listener, key, reply, *, expired, observation=None):
    """The fixture side of CLITransport v1, using the fixture user's real peer PID."""
    def tag(role, transcript, payload=b""):
        return hmac.digest(key, b"mitten-cli-v1" + bytes([role]) + transcript + payload, "sha256")

    with listener.accept()[0] as client, client.makefile("rb") as frames:
        client.settimeout(3)
        nonce = frames.read(32)
        require(len(nonce) == 32, "missing CLITransport client nonce")
        server_nonce = secrets.token_bytes(32)
        transcript = nonce + server_nonce
        client.sendall(server_nonce + tag(1, transcript))
        size = int.from_bytes(frames.read(4), "big")
        require(0 < size <= 4096, "bad CLITransport request size")
        body = frames.read(size)
        require(len(body) == size and hmac.compare_digest(frames.read(32), tag(2, transcript, body)),
                "bad CLITransport request tag")
        setup = reply["clientSetup"]
        request = json.loads(body)
        plan = dict(version=1, action="clientSetupPlan", ids=[], limit=20,
                    setupOrigin=setup["origin"], setupRuntime=setup["runtime"])
        if observation is not None and request != plan:
            response = observation.respond(request, plan, reply)
        else:
            require(request == plan, "unexpected request to the setup-only grant")
            response = dict(version=1, error="expired", rows=[], truncated=False) if expired else reply
        payload = json.dumps(response).encode()
        client.sendall(len(payload).to_bytes(4, "big") + payload + tag(3, transcript, payload))


@contextmanager
def setup_grant(root, path):
    private = root / "grant"
    home = root / "home"
    scratch = root / "tmp"
    for directory in (private, home, scratch):
        directory.mkdir(mode=0o700)
    with socket.socket(socket.AF_UNIX) as listener:
        socket_path = private / "socket"
        listener.bind(str(socket_path))
        socket_path.chmod(0o600)
        listener.listen(1)
        key = secrets.token_bytes(32)
        grant = private_json(private / "token", dict(version=1, socketPath=str(socket_path),
                                                     serverPID=os.getpid(), key=base64.b64encode(key).decode()))
        environment = dict(PATH=str(path), LC_ALL="C", HOME=str(home), TMPDIR=str(scratch), MITTEN_GRANT=grant)
        yield listener, key, environment


def run_client(wrapper, root, path, parcel, reply, command, *, timeout="10s", approve=True, use_terminal=True, observation=None,
               certificate=None, password=None, expired=lambda approved: False, on_tick=lambda process, requests: None,
               access=None):
    with ExitStack() as resources:
        listener, key, environment = access if access is not None else resources.enter_context(setup_grant(root, path))
        home, scratch = Path(environment["HOME"]), Path(environment["TMPDIR"])
        setup = reply["clientSetup"]
        argv = [wrapper, "client", "run", "--runtime", setup["runtime"], "--origin", setup["origin"],
                "--ca", str(certificate or parcel.capture_ca), "--timeout", timeout, "--json", "--", *command]
        if observation is not None:
            argv.insert(3, "--observe")
        pass_fds = ()
        master = None
        if use_terminal:
            master, slave = os.openpty()
            resources.callback(os.close, master)
            # Keep the PTY alive between the CLI's separate /dev/tty opens.
            resources.callback(os.close, slave)
            pass_fds = (slave,)
            argv = [sys.executable, "-B", "-I", "-c", ATTACH_TTY, str(slave), *argv]
        stdin = subprocess.DEVNULL if use_terminal else subprocess.PIPE
        process = subprocess.Popen(argv, stdin=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   env=environment, cwd=root, pass_fds=pass_fds, start_new_session=True)
        resources.enter_context(process)
        resources.callback(stop, process)
        if process.stdin:
            # Attempt approval from redirected stdin in a session with no terminal.
            with process.stdin as redirected:
                redirected.write(b"RUN\n")
        selector = resources.enter_context(selectors.DefaultSelector())
        selector.register(listener, selectors.EVENT_READ, "grant")
        selector.register(process.stdout, selectors.EVENT_READ, "stdout")
        selector.register(process.stderr, selectors.EVENT_READ, "stderr")
        if master is not None:
            selector.register(master, selectors.EVENT_READ, "tty")
        streams = {name: bytearray() for name in ("stdout", "stderr", "tty")}
        open_pipes = {"stdout", "stderr"}
        requests, expiry_replies = 0, 0
        password = (password or parcel.password).encode()
        prompts = [(APPROVE_PROMPT, b"RUN\n" if approve else b"NO\n")]
        if approve:
            prompts.append((PASSWORD_PROMPT, password + b"\n"))
        answers = 0
        deadline = time.monotonic() + 25
        while open_pipes or process.poll() is None:
            require(time.monotonic() < deadline, f"{root.name}: CLI did not finish")
            on_tick(process, requests)
            for event, _ in selector.select(.05):
                channel = event.data
                if channel == "grant":
                    is_expired = expired(approve and answers > 0)
                    serve_setup(listener, key, reply, expired=is_expired, observation=observation)
                    requests += 1
                    expiry_replies += is_expired
                    continue
                try:
                    chunk = os.read(event.fd, 4096)
                except OSError as error:
                    if channel != "tty" or error.errno != errno.EIO:
                        raise
                    chunk = b""  # A closed pseudoterminal can report EIO.
                if not chunk:
                    selector.unregister(event.fileobj)
                    open_pipes.discard(channel)
                    continue
                data = streams[channel]
                data.extend(chunk)
                require(len(data) <= 256 * 1024, f"{root.name}: excessive output on {channel}")
                if channel == "tty" and prompts and prompts[0][0] in data:
                    _, answer = prompts.pop(0)
                    os.write(master, answer)
                    answers += 1
        exit_code = process.wait()
        if master is not None:
            os.set_blocking(master, False)
            try:
                while chunk := os.read(master, 4096):
                    streams["tty"].extend(chunk)
            except BlockingIOError:
                pass
        if observation is not None and exit_code == 0:
            observation.verify(wrapper, environment, listener, key, reply, streams)

    for channel, data in streams.items():
        for secret in {password, parcel.password.encode()}:
            require(secret not in data and base64.b64encode(b"mitten:" + secret) not in data,
                    f"{root.name}: credential on {channel}")
    for channel in ("stdout", "stderr"):
        require(APPROVE_PROMPT not in streams[channel] and PASSWORD_PROMPT not in streams[channel],
                f"{root.name}: prompt escaped the private terminal")
    require(not any(scratch.iterdir()) and not any(home.iterdir()), f"{root.name}: CLI left scratch or home files")
    detail = (f"CLI exit {exit_code}, setup requests {requests}, "
              f"private prompts answered {answers}, stderr bytes {len(streams['stderr'])}")
    require(requests > 0, f"{root.name}: no authenticated setup request ({detail})")
    return exit_code, bytes(streams["stdout"]), bytes(streams["tty"]), expiry_replies, detail


def check_record(result, scope, origin, runtime, state, *, child_exit=None, child_failed=False,
                 connection="unobserved", observed=False):
    exit_code, output, tty, _, detail = result
    expected_exit = 0 if state == "exited" else 8
    require(exit_code == expected_exit, f"{runtime} {state}: expected CLI exit {expected_exit} ({detail})")
    require(APPROVE_PROMPT in tty and PASSWORD_PROMPT in tty, f"{runtime} {state}: missing private prompts")
    require(len(output.splitlines()) == 1, f"{runtime} {state}: expected one stdout record")
    report = json.loads(output)
    run = report.get("clientRun", {})
    run_id = run.get("id")
    require(isinstance(run_id, str) and len(run_id) == 36 and str(UUID(run_id)) == run_id.lower(),
            f"{runtime} {state}: invalid run ID")
    expected_run = dict(id=run_id, origin=origin, runtime=runtime, state=state,
                        cleanedUp=True, connection=connection)
    if observed:
        expected_run["checkRequested"] = True
    if child_failed:
        child_exit = run.get("exitCode")
        require(type(child_exit) is int and child_exit > 0, f"{runtime} {state}: child did not report failure")
    if child_exit is not None:
        expected_run["exitCode"] = child_exit
    if state == "accessLost":
        scope = dict(scope, expiresIn=0)
    require(report == dict(version=1, scope=scope, rows=[], truncated=False, clientRun=expected_run),
            f"{runtime} {state}: unexpected stdout record")
    return run_id


def order_args(runtime, origin, marker, quantity):
    if runtime == "node":
        return ["node", str(NODE_SCRIPT), origin, marker, str(quantity)]
    return ["curl", "--header", "Content-Type: application/json", "--header", f"X-Mitten-Test: {marker}",
            "--data-binary", json.dumps({"quantity": quantity}), f"{origin}/v1/orders"]


def check_exchange(parcel, marker, quantity):
    status = 422 if quantity == 0 else 201
    body = NORMAL if quantity == 0 else {"ok": True, "received": {"quantity": quantity}}
    one_receipt(parcel.origin_log, marker, quantity, status)
    app = parcel.app
    row = app.wait(lambda event: event["type"] == "request" and marked(event.get("request", {}), marker))
    require(row.get("source") == "proxyListener" and row.get("destination") == urlsplit(parcel.origin).netloc and
            row.get("method") == "POST" and row.get("url") == f"{parcel.origin}/v1/orders",
            f"{marker}: unexpected captured route or method")
    flow_id = row["flowID"]
    request = app.wait(lambda event: event["type"] == "request" and event.get("flowID") == flow_id and
                       "body" in event.get("request", {}))
    require(json.loads(request["request"]["body"]["text"]) == {"quantity": quantity},
            f"{marker}: unexpected captured request body")
    reply = app.wait(lambda event: event["type"] == "response" and event.get("flowID") == flow_id)
    require(reply.get("status") == status and marked(reply.get("response", {}), marker) and
            json.loads(reply["response"]["body"]["text"]) == body, f"{marker}: unexpected captured response")
    print(f"PASS {marker} HTTP {status}; decoded through the protected listener; receipts 1", flush=True)
    return flow_id


def child_stopped(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    return False


def check_direct(curl, parcel, marker):
    direct = curl_order(curl, parcel.unrelated_origin, parcel.unrelated_ca, marker, 1)
    require((direct["exit"], direct["connect"], direct["status"]) == (0, 0, 201),
            f"{marker}: unrelated direct connection failed")
    one_receipt(parcel.unrelated_log, marker, 1, 201)


def exercise_lifecycle(wrapper, root, path, parcel, scope, prefix, curl, active_control):
    reply = setup_reply(parcel, scope, "node")
    script = root / "lifecycle.mjs"
    script.write_text(LIFECYCLE_SCRIPT)
    run_ids = []
    password = parcel.password.encode()
    basic = base64.b64encode(b"mitten:" + password)
    private_hashes = {hashlib.sha256(value).hexdigest() for value in (password, basic)}

    preflight = {"declined", "expired", "stale", "no-terminal", "wrong-ca"}
    for sample in ("declined", "expired", "stale", "no-terminal", "wrong-ca", "exited", "timedOut", "cancelled",
                   "accessLost"):
        work = root / sample
        work.mkdir(mode=0o700)
        ready = work / "ready"
        sent_interrupt = False
        direct_order = None

        def cancel(process, requests):
            nonlocal sent_interrupt, direct_order
            if sample != "cancelled" or sent_interrupt or not ready.exists():
                return
            if direct_order is None:
                child_pid = json.loads(ready.read_text())["pid"]
                require(not child_stopped(child_pid), f"{active_control}: configured child exited before control")
                future = direct_clients.submit(check_direct, curl, parcel, active_control)
                direct_order = (future, requests, child_pid)
                return
            future, start_requests, child_pid = direct_order
            if future.done():
                future.result()
                # Service setup refreshes while curl runs, then wait for proof
                # that the approved run stayed alive through a refresh.
                if requests > start_requests:
                    require(not child_stopped(child_pid), f"{active_control}: configured child exited during control")
                    print(f"PASS {active_control} direct HTTP 201 while approved Node child was live; receipts 1",
                          flush=True)
                    process.send_signal(signal.SIGINT)
                    sent_interrupt = True

        def expire(approved):
            return sample == "expired" or (sample == "stale" and approved) or (
                sample == "accessLost" and ready.exists())

        behavior = "exit" if sample == "exited" else "stall"
        timeout = {"timedOut": "4s", "cancelled": "15s"}.get(sample, "10s")
        with ThreadPoolExecutor(max_workers=1) as direct_clients:
            result = run_client(wrapper, work, path, parcel, reply, ["node", str(script), str(ready), behavior],
                                timeout=timeout, approve=sample != "declined", use_terminal=sample != "no-terminal",
                                certificate=parcel.origin_ca if sample == "wrong-ca" else None,
                                expired=expire, on_tick=cancel)
        exit_code, output, tty, expiry_replies, detail = result
        if sample in preflight:
            require(exit_code == 5 and not output and not ready.exists() and PASSWORD_PROMPT not in tty,
                    f"{sample}: preflight did not deny launch ({detail})")
            require((APPROVE_PROMPT in tty) == (sample in ("declined", "stale")),
                    f"{sample}: unexpected approval prompt")
        else:
            require(ready.is_file(), f"{sample}: child did not run with the grant removed")
            child = json.loads(ready.read_text())
            require(poll_until(lambda: child_stopped(child["pid"])), f"{sample}: spawned process remained alive")
            require(private_hashes.isdisjoint(child["hashes"]), f"{sample}: listener credential reached the child")
            run_ids.append(check_record(result, scope, parcel.origin, "node", sample,
                                        child_exit=23 if sample == "exited" else None))
        require(bool(expiry_replies) == (sample in ("expired", "stale", "accessLost")),
                f"{sample}: unexpected grant expiry result")
        require(sent_interrupt == (sample == "cancelled"), f"{sample}: cancellation not exercised")
        print(f"PASS {prefix}-{sample} CLI exit {exit_code}; process and file cleanup verified", flush=True)
    return run_ids


def exercise_crash(wrapper, root, path, parcel, scope, prefix):
    reply = setup_reply(parcel, scope, "node")
    script = root / "lifecycle.mjs"
    crashed, survivor = root / "crashed", root / "survivor"
    for directory in (crashed, survivor):
        directory.mkdir(mode=0o700)
    crashed_ready, survivor_ready = crashed / "ready", survivor / "ready"
    release = survivor / "release"
    survivor_marker, restart_marker = f"{prefix}-survivor", f"{prefix}-restart"
    with ExitStack() as resources, ThreadPoolExecutor(max_workers=1) as client:
        access = resources.enter_context(setup_grant(crashed, path))
        surviving = client.submit(run_client, wrapper, survivor, path, parcel, reply,
                                  ["node", str(script), str(survivor_ready), "survive", str(release),
                                   parcel.origin, survivor_marker], timeout="20s")
        connection = None

        def kill_launcher(process, _requests):
            nonlocal connection
            if connection is not None or not (crashed_ready.exists() and survivor_ready.exists()):
                return
            group = json.loads(crashed_ready.read_text())
            require(os.getpgid(group["pid"]) == os.getpgid(group["member"]) == group["pid"],
                    "crash fixture leader and descendant did not share their own group")
            require(not child_stopped(json.loads(survivor_ready.read_text())["pid"]),
                    "surviving grant's client did not overlap the crash")
            connection = resources.enter_context(socket.create_connection(("127.0.0.1", group["port"]), timeout=3))
            # Leave an incomplete CONNECT pending on the doomed run's relay.
            connection.sendall(b"CONNECT ")
            process.kill()

        try:
            result = run_client(wrapper, crashed, path, parcel, reply,
                                ["node", str(script), str(crashed_ready), "crash"], timeout="15s",
                                on_tick=kill_launcher, access=access)
            exit_code, output, _, _, detail = result
            require(exit_code == -signal.SIGKILL and not output and connection is not None,
                    f"crash did not kill the CLI without a receipt ({detail})")
            try:
                require(connection.recv(1) == b"", "crashed CLI left a live relay connection")
            except ConnectionResetError:
                pass
            group = json.loads(crashed_ready.read_text())
            require(poll_until(lambda: all(child_stopped(group[key]) for key in ("pid", "member", "supervisor"))),
                    "crashed CLI left its foreground group or supervisor alive")
            with socket.socket() as probe:
                probe.settimeout(1)
                require(probe.connect_ex(("127.0.0.1", group["port"])) == errno.ECONNREFUSED,
                        "crashed CLI left a listening relay socket")
            require(not child_stopped(json.loads(survivor_ready.read_text())["pid"]),
                    "crash cleanup killed the other granted run")
        finally:
            release.touch()

        survivor_result = surviving.result()
        survivor_id = check_record(survivor_result, scope, parcel.origin, "node", "exited", child_exit=0,
                                   connection="connected")
        survivor_flow = check_exchange(parcel, survivor_marker, 1)
        restart = run_client(wrapper, crashed, path, parcel, reply, order_args("node", parcel.origin, restart_marker, 1),
                             access=access)
        restart_id = check_record(restart, scope, parcel.origin, "node", "exited", child_exit=0, connection="connected")
        restart_flow = check_exchange(parcel, restart_marker, 1)
    print(f"PASS {prefix}-crashed SIGKILL; group, supervisor and relay gone; simultaneous grant and restart verified",
          flush=True)
    return (survivor_id, restart_id), (survivor_flow, restart_flow), (survivor_marker, restart_marker)


def exercise(wrapper, engine, curl, node, observe):
    prefix = f"client-run-{secrets.token_hex(5)}"
    active_control = f"{prefix}-unrelated-active"
    unrelated = f"{prefix}-unrelated"
    parent_environment = dict(os.environ)
    print(f"MARKER {prefix}", flush=True)
    with ExitStack() as resources, parcel_fixture(engine) as parcel:
        root = fixture_root(resources, "mitten-client-run-")
        path = root / "bin"
        path.mkdir(mode=0o700)
        (path / "curl").symlink_to(curl)
        (path / "node").symlink_to(node)
        scope = dict(host="localhost", state="live", session=str(uuid4()).upper(), mode="proxyListener",
                     expiresIn=240, hostInspectionActive=True)
        parcel.app.ok("setPolicy", **policy(development=True, domains=["localhost"], revision=2))
        decoded, expected_receipts, run_ids = set(), [], []

        for runtime in ("curl", "node"):
            reply = setup_reply(parcel, scope, runtime)
            for quantity in (0, 1):
                marker = f"{prefix}-{runtime}-{quantity}"
                work = root / f"{runtime}-{quantity}"
                work.mkdir(mode=0o700)
                command = order_args(runtime, parcel.origin, marker, quantity)
                observation = ObservedOrder(parcel, 201 if quantity else 422) if observe else None
                result = run_client(wrapper, work, path, parcel, reply, command, observation=observation)
                run_ids.append(check_record(result, scope, parcel.origin, runtime, "exited", child_exit=0,
                                            connection="connected", observed=observe))
                decoded.add(check_exchange(parcel, marker, quantity))
                expected_receipts.append(marker)
        bad_password = f"{prefix}-wrong-password"
        work = root / "wrong-password"
        work.mkdir(mode=0o700)
        reply = setup_reply(parcel, scope, "curl")
        command = order_args("curl", parcel.origin, bad_password, 0)
        result = run_client(wrapper, work, path, parcel, reply, command, password=secrets.token_hex(32))
        run_ids.append(check_record(result, scope, parcel.origin, "curl", "exited", child_failed=True,
                                    connection="proxyAuthentication"))
        require(not any(row["marker"] == bad_password for row in receipts(parcel.origin_log)),
                f"{bad_password}: Parcel received the unauthenticated request")
        print(f"PASS {bad_password} proxy authentication rejected; receipts 0", flush=True)
        run_ids.extend(exercise_lifecycle(wrapper, root, path, parcel, scope, prefix, curl, active_control))
        crash_runs, crash_flows, crash_receipts = exercise_crash(wrapper, root, path, parcel, scope, prefix)
        run_ids.extend(crash_runs)
        decoded.update(crash_flows)
        expected_receipts.extend(crash_receipts)

        check_direct(curl, parcel, unrelated)
        require([row["marker"] for row in receipts(parcel.origin_log)] == expected_receipts,
                "unexpected receipt at protected Parcel origin")
        require([row["marker"] for row in receipts(parcel.unrelated_log)] == [active_control, unrelated],
                "unexpected receipt at unrelated Parcel origin")

    events = parcel.app.seen()
    require(not root.exists(), "CLI fixture scratch remained")
    require(len(decoded) == len(expected_receipts), "expected a distinct flow per marked receipt")
    require(len(run_ids) == len(set(run_ids)), "duplicate client run ID")
    for kind in ("request", "response"):
        require({event["flowID"] for event in events if event["type"] == kind} == decoded,
                f"unexpected decoded {kind}, including from the unrelated client")
    capture = json.dumps(events)
    require(all(marker not in capture for marker in (active_control, unrelated)),
            "unrelated request marker reached the listener")
    unrelated_destination = urlsplit(parcel.unrelated_origin).netloc
    require(not any(event["type"] == "tunnel" and event.get("destination") == unrelated_destination
                    for event in events), "unrelated tunnel reached the listener")
    require(os.environ == parent_environment, "parent environment changed")
    print(f"PASS {unrelated} direct HTTP 201; receipts 1; CLI fixture scratch removed; parent environment unchanged",
          flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, help="Mitten.app with the bundled CLI wrapper")
    parser.add_argument("--observe", action="store_true", help="also verify client check against marked engine events")
    parser.add_argument("--engine", type=Path, help="mitmdump override (default: the bundled engine)")
    parser.add_argument("--curl", default="/usr/bin/curl", help="curl binary")
    parser.add_argument("--node", default="node", help="Node binary with --use-env-proxy support")
    args = parser.parse_args()
    contents = args.app.resolve() / "Contents"
    wrapper = contents / "Resources/CLI/mitten"
    engine = args.engine or contents / "Helpers/mitmproxy.app/Contents/MacOS/mitmdump"
    curl, node = shutil.which(args.curl), shutil.which(args.node)
    if not all(os.access(item, os.X_OK) for item in (wrapper, engine)) or curl is None or node is None:
        parser.error("require the bundled CLI wrapper and executable mitmdump, curl and Node")
    exercise(str(wrapper), engine.resolve(), Path(curl).resolve(), Path(node).resolve(), args.observe)
