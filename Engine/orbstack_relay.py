"""Private CONNECT transport for the explicit OrbStack project bridge."""

import asyncio
import base64
import hmac
import http.client
import ipaddress
import json
import os
import re
import socket
import stat
import struct


API = "/v1.47"
OWNER = "dev.mitten.orbstack.session"
ID = re.compile(r"[0-9a-f]{64}")
NAME = re.compile(r"mitten-orb-[a-f0-9]{32}")
LABEL = re.compile(r"[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?")
SETUP_TIMEOUT = 5
IDLE_TIMEOUT = 45
# How long an origin may take to start answering a request. PEER's own socket timeout matches it.
RESPONSE_TIMEOUT = 600
MAX_TUNNELS = 32
# The longest Docker stream frame the relay reads.
DOCKER_FRAME_LIMIT = 1024 * 1024

# This helper runs as the unprivileged user inside the sole attached container.
PEER = """
import ipaddress, os, socket, sys, threading

host, port, network, gateway, own = sys.argv[1:]
network = ipaddress.IPv4Network(network)
excluded = {ipaddress.IPv4Address(gateway), ipaddress.IPv4Address(own), network.network_address, network.broadcast_address}
def copy_input(upstream):
    try:
        while data := os.read(0, 65536):
            upstream.sendall(data)
        upstream.shutdown(socket.SHUT_WR)
    except OSError:
        upstream.close()

try:
    answers = {ipaddress.IPv4Address(row[4][0]) for row in
               socket.getaddrinfo(host + '.', int(port), socket.AF_INET, socket.SOCK_STREAM)}
    if len(answers) != 1:
        sys.exit(2)
    address = answers.pop()
    if address not in network or address in excluded:
        sys.exit(2)
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as upstream:
        upstream.settimeout(4)
        upstream.connect((str(address), int(port)))
        upstream.settimeout(600)
        output = sys.stdout.buffer
        output.write(('OK ' + str(address) + '\\n').encode('ascii'))
        output.flush()
        threading.Thread(target=copy_input, args=(upstream,), daemon=True).start()
        while data := upstream.recv(65536):
            output.write(data)
            output.flush()
except OSError:
    sys.exit(2)
"""


class UnixDockerConnection(http.client.HTTPConnection):
    def __init__(self, path):
        super().__init__("docker", timeout=SETUP_TIMEOUT)
        self.path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self.path)


def docker_json(socket_path, method, path, payload=None):
    connection = UnixDockerConnection(socket_path)
    try:
        body = json.dumps(payload).encode() if payload is not None else None
        connection.request(method, API + path, body, {"Content-Type": "application/json"})
        response = connection.getresponse()
        data = response.read(256 * 1024 + 1)
        if response.status not in (200, 201) or len(data) > 256 * 1024:
            raise ValueError("Docker request failed")
        return json.loads(data)
    finally:
        connection.close()


async def bounded(operation, seconds=IDLE_TIMEOUT):
    return await asyncio.wait_for(operation, seconds)


async def stdout_records(reader):
    """Docker non-TTY output interleaves stdout and stderr on the hijacked socket."""
    stderr = 0
    while True:
        try:
            header = await reader.readexactly(8)
        except asyncio.IncompleteReadError as error:
            if error.partial:
                raise ValueError("Truncated Docker stream") from error
            return
        kind, length = struct.unpack("!B3xI", header)
        if header[1:4] != b"\0\0\0" or kind not in (1, 2) or length > DOCKER_FRAME_LIMIT:
            raise ValueError("Invalid Docker stream")
        if kind == 2:
            stderr += length
            if stderr > 65536:
                raise ValueError("Too much Docker stderr")
        chunk = await reader.readexactly(length)
        if kind == 1 and chunk:
            yield chunk


async def setup_record(records):
    pending = b""
    async for chunk in records:
        line, separator, rest = (pending + chunk).partition(b"\n")
        if len(line) > 32:
            break
        if separator:
            if not line.startswith(b"OK "):
                break
            return str(ipaddress.IPv4Address(line[3:].decode("ascii"))), rest
        pending = line
    raise ValueError("Origin tunnel unavailable")


async def forward_tunnel(reader, writer, peer, records, timeout=IDLE_TIMEOUT, response_timeout=RESPONSE_TIMEOUT):
    clock = asyncio.get_running_loop().time
    activity = clock()
    drain_deadline = float("inf")
    # Request bytes have gone up since the last response bytes came back, so the origin owes an
    # answer. A slow origin then gets response_timeout; a quiet kept-alive connection gets timeout.
    awaiting = False
    changed = asyncio.Event()

    async def upload():
        nonlocal activity, awaiting, drain_deadline
        while data := await reader.read(65536):
            peer.write(data)
            await peer.drain()
            activity = clock()
            awaiting = True
        peer.write_eof()
        drain_deadline = clock() + timeout
        changed.set()

    async def download():
        nonlocal activity, awaiting
        async for data in records:
            writer.write(data)
            await writer.drain()
            activity = clock()
            if awaiting:
                awaiting = False
                changed.set()

    async def idle_watch():
        while True:
            limit = response_timeout if awaiting else timeout
            delay = min(activity + limit, drain_deadline) - clock()
            if delay <= 0:
                raise asyncio.TimeoutError("OrbStack tunnel idle or drain expired")
            # Wake early when the deadline shortens: an answer arrived or the request side closed.
            changed.clear()
            try:
                await asyncio.wait_for(changed.wait(), delay)
            except asyncio.TimeoutError:
                pass

    receiver = asyncio.create_task(download())
    tasks = {asyncio.create_task(upload()), receiver, asyncio.create_task(idle_watch())}
    pending = tasks
    try:
        while True:
            done, pending = await asyncio.wait(pending, return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                task.result()
            if receiver in done:
                return
    finally:
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)


class OrbStackConnector:
    def __init__(self, route, ports, alive, report):
        if type(route) is not dict or set(route) != {"host", "socket", "container", "owner", "network", "gateway", "address"}:
            raise ValueError("Invalid OrbStack route")
        if (not all(type(value) is str for value in route.values()) or not LABEL.fullmatch(route["host"])
                or not ID.fullmatch(route["container"]) or not NAME.fullmatch(route["owner"]) or len(set(ports.values())) != len(ports)):
            raise ValueError("Invalid OrbStack route")
        self.socket = os.path.expanduser("~/.orbstack/run/docker.sock")
        identity = os.lstat(self.socket)
        if route["socket"] != self.socket or not stat.S_ISSOCK(identity.st_mode) or identity.st_uid != os.getuid():
            raise ValueError("OrbStack socket unavailable")
        self.network = ipaddress.IPv4Network(route["network"])
        gateway, address = (ipaddress.IPv4Address(route[key]) for key in ("gateway", "address"))
        private = (ipaddress.IPv4Network(prefix) for prefix in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"))
        if not any(self.network.subnet_of(prefix) for prefix in private) or not gateway in self.network or not address in self.network:
            raise ValueError("Invalid private subnet")
        self.excluded = {gateway, address, self.network.network_address, self.network.broadcast_address}
        self.route = route
        self.targets = {f'{route["host"]}:{port}': port for port in ports.values()}
        self.authorization = b"Basic " + base64.b64encode(b"mitten-relay:" + os.urandom(32).hex().encode())
        self.alive = alive
        self.report = report
        self.tasks = set()
        self.listener = None

    async def start(self):
        self.listener = await asyncio.start_server(self.connect, "127.0.0.1", 0, limit=8192)
        return self.listener.sockets[0].getsockname()[:2]

    def close(self):
        if self.listener:
            self.listener.close()
        for task in tuple(self.tasks):
            task.cancel()

    async def docker(self, method, path, payload=None):
        return await asyncio.to_thread(docker_json, self.socket, method, path, payload)

    async def create_exec(self, port):
        route = self.route
        container = route["container"]
        info = await self.docker("GET", f"/containers/{container}/json")
        if (info.get("Id") != container or not info["State"]["Running"]
                or info["Config"]["Labels"].get(OWNER) != route["owner"] or not self.alive()):
            raise ValueError("OrbStack container unavailable")
        args = ["python", "-I", "-u", "-c", PEER, route["host"], str(port), route["network"], route["gateway"], route["address"]]
        result = await self.docker("POST", f"/containers/{container}/exec",
                                   {"Tty": False, "AttachStdin": True, "AttachStdout": True, "AttachStderr": True, "Cmd": args})
        identifier = result["Id"]
        if not ID.fullmatch(identifier):
            raise ValueError("Invalid Docker exec")
        check = await self.docker("GET", f"/exec/{identifier}/json")
        if check.get("ID") != identifier or check.get("ContainerID") != container or not self.alive():
            raise ValueError("Unexpected Docker exec owner")
        return identifier

    async def start_exec(self, identifier):
        reader, writer = await asyncio.open_unix_connection(self.socket, limit=16384)
        try:
            body = b'{"Detach":false,"Tty":false}'
            writer.write(f"POST {API}/exec/{identifier}/start HTTP/1.1\r\nHost: docker\r\n"
                         f"Connection: Upgrade\r\nUpgrade: tcp\r\nContent-Type: application/json\r\n"
                         f"Content-Length: {len(body)}\r\n\r\n".encode() + body)
            await writer.drain()
            reply = await reader.readuntil(b"\r\n\r\n")
            if not reply.startswith(b"HTTP/1.1 101 "):
                raise ValueError("Docker exec attach failed")
            return reader, writer
        except BaseException:
            writer.close()
            raise

    async def refuse(self, reader, writer):
        """Answer a CONNECT the relay has no room for, so the client reports why rather than a dropped connection."""
        try:
            # Read the request first: closing with it unread can reset the connection before the reply arrives.
            await bounded(reader.readuntil(b"\r\n\r\n"), SETUP_TIMEOUT)
            writer.write(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            await bounded(writer.drain(), SETUP_TIMEOUT)
        except (OSError, asyncio.TimeoutError, asyncio.IncompleteReadError, asyncio.LimitOverrunError):
            pass
        finally:
            writer.close()

    def parse_connect(self, header):
        first, *fields = header[:-4].split(b"\r\n")
        method, target, version = first.decode("ascii").split(" ")
        values = {}
        for field in fields:
            name, separator, value = field.partition(b": ")
            key = name.lower()
            if not separator or key not in (b"host", b"proxy-authorization") or key in values:
                raise ValueError("Invalid relay header")
            values[key] = value
        if (method != "CONNECT" or version != "HTTP/1.1" or values.get(b"host") != target.encode("ascii")
                or not hmac.compare_digest(values.get(b"proxy-authorization", b""), self.authorization)):
            raise ValueError("Invalid relay request")
        return self.targets[target]

    async def connect(self, reader, writer):
        if not self.alive() or len(self.tasks) >= MAX_TUNNELS:
            await self.refuse(reader, writer)
            return
        task = asyncio.current_task()
        self.tasks.add(task)
        peer = None
        acknowledged = False
        try:
            port = self.parse_connect(await bounded(reader.readuntil(b"\r\n\r\n"), SETUP_TIMEOUT))
            identifier = await bounded(self.create_exec(port), SETUP_TIMEOUT)
            remote, peer = await bounded(self.start_exec(identifier), SETUP_TIMEOUT)
            records = stdout_records(remote)
            destination, rest = await bounded(setup_record(records), SETUP_TIMEOUT)
            address = ipaddress.IPv4Address(destination)
            if not self.alive() or address not in self.network or address in self.excluded:
                raise ValueError("Origin tunnel unavailable")
            self.report(writer.get_extra_info("peername"), destination, port)
            writer.write(b"HTTP/1.1 200 Connection established\r\n\r\n" + rest)
            acknowledged = True
            await bounded(writer.drain())
            await forward_tunnel(reader, writer, peer, records)
        except (OSError, asyncio.TimeoutError, asyncio.IncompleteReadError, asyncio.LimitOverrunError,
                http.client.HTTPException, UnicodeError, ValueError, TypeError, KeyError, AttributeError):
            if not acknowledged:
                writer.write(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        finally:
            self.tasks.discard(task)
            if peer is not None:
                peer.close()
            writer.close()
