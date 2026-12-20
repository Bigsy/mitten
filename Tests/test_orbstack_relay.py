import asyncio
import io
import struct
import unittest
from unittest.mock import AsyncMock, MagicMock, patch

from Engine.orbstack_relay import (MAX_TUNNELS, RESPONSE_TIMEOUT, OrbStackConnector, PEER, forward_tunnel, setup_record,
                                   stdout_records)


def frame(kind, payload):
    return struct.pack("!B3xI", kind, len(payload)) + payload


class ExecStreamTests(unittest.IsolatedAsyncioTestCase):
    async def test_fragmented_frames_keep_binary_payload_after_setup(self):
        reader = asyncio.StreamReader()
        records = stdout_records(reader)
        setup = asyncio.create_task(setup_record(records))
        data = frame(1, b"OK 172.19.") + frame(2, b"diagnostic") + frame(1, b"0.11\n\x16\x03") + frame(1, b"\x00")
        for part in (data[:3], data[3:12], data[12:36], data[36:]):
            reader.feed_data(part)
            await asyncio.sleep(0)
        reader.feed_eof()
        self.assertEqual(await setup, ("172.19.0.11", b"\x16\x03"))
        self.assertEqual([chunk async for chunk in records], [b"\x00"])

    async def test_stdout_setup_cannot_be_faked_on_stderr(self):
        reader = asyncio.StreamReader()
        reader.feed_data(frame(2, b"OK 172.19.0.11\n"))
        reader.feed_eof()
        with self.assertRaisesRegex(ValueError, "unavailable"):
            await setup_record(stdout_records(reader))

    async def test_truncated_header_fails_closed(self):
        reader = asyncio.StreamReader()
        reader.feed_data(b"\x01\x00\x00")
        reader.feed_eof()
        with self.assertRaisesRegex(ValueError, "Truncated"):
            await stdout_records(reader).__anext__()


class ExecIdentityTests(unittest.IsolatedAsyncioTestCase):
    def connector(self, responses):
        connector = OrbStackConnector.__new__(OrbStackConnector)
        connector.route = {"container": "f" * 64, "owner": "mitten-orb-" + "f" * 32,
                           "host": "orders", "network": "172.19.0.0/24", "gateway": "172.19.0.1", "address": "172.19.0.2"}
        connector.alive = lambda: True
        connector.docker = AsyncMock(side_effect=responses)
        return connector

    async def test_name_fallback_cannot_create_an_exec(self):
        connector = self.connector([{"Id": "a" * 64}])
        with self.assertRaisesRegex(ValueError, "container unavailable"):
            await connector.create_exec(8443)
        self.assertEqual(connector.docker.await_count, 1)

    async def test_mismatched_exec_owner_cannot_produce_a_startable_id(self):
        owner = "mitten-orb-" + "f" * 32
        info = {"Id": "f" * 64, "State": {"Running": True}, "Config": {"Labels": {"dev.mitten.orbstack.session": owner}}}
        connector = self.connector([info, {"Id": "b" * 64}, {"ID": "b" * 64, "ContainerID": "a" * 64}])
        with self.assertRaisesRegex(ValueError, "exec owner"):
            await connector.create_exec(8443)
        self.assertEqual(connector.docker.await_count, 3)


class CapacityTests(unittest.IsolatedAsyncioTestCase):
    @staticmethod
    def connector(alive=True):
        connector = OrbStackConnector.__new__(OrbStackConnector)
        connector.alive = lambda: alive
        connector.tasks = {object() for _ in range(MAX_TUNNELS)}
        connector.docker = AsyncMock(side_effect=AssertionError("a refused tunnel never reaches Docker"))
        return connector

    @staticmethod
    def writer():
        writer = MagicMock()
        writer.drain = AsyncMock()
        return writer

    async def test_a_full_relay_answers_503_instead_of_dropping_the_connection(self):
        for connector in (self.connector(), self.connector(alive=False)):
            reader = asyncio.StreamReader()
            reader.feed_data(b"CONNECT orders:8443 HTTP/1.1\r\nHost: orders:8443\r\n\r\n")
            writer = self.writer()
            await connector.connect(reader, writer)
            writer.write.assert_called_once()
            self.assertTrue(writer.write.call_args.args[0].startswith(b"HTTP/1.1 503 "))
            writer.close.assert_called_once()
            self.assertEqual(len(connector.tasks), MAX_TUNNELS)

    async def test_a_refused_client_that_sends_nothing_is_closed(self):
        reader = asyncio.StreamReader()
        reader.feed_eof()
        writer = self.writer()
        await self.connector().connect(reader, writer)
        writer.write.assert_not_called()
        writer.close.assert_called_once()


class TunnelLifetimeTests(unittest.IsolatedAsyncioTestCase):
    @staticmethod
    def sink():
        writer = MagicMock()
        writer.drain = AsyncMock()
        return writer

    async def test_quiet_input_does_not_cut_off_an_active_response(self):
        async def response():
            for _ in range(8):
                await asyncio.sleep(0.035)
                yield b"chunk"

        output = self.sink()
        await forward_tunnel(asyncio.StreamReader(), output, self.sink(), response(), timeout=0.18)
        self.assertEqual(output.write.call_count, 8)

    async def test_idle_tunnel_expires(self):
        async def response():
            await asyncio.sleep(10)
            yield b"late"

        with self.assertRaises(asyncio.TimeoutError):
            await forward_tunnel(asyncio.StreamReader(), self.sink(), self.sink(), response(), timeout=0.08)

    async def test_a_slow_origin_keeps_the_tunnel_while_its_answer_is_owed(self):
        async def response():
            await asyncio.sleep(0.3)
            yield b"late answer"

        reader = asyncio.StreamReader()
        reader.feed_data(b"request")
        output = self.sink()
        await forward_tunnel(reader, output, self.sink(), response(), timeout=0.08, response_timeout=2)
        output.write.assert_called_once_with(b"late answer")

    async def test_an_unanswered_request_expires_at_the_response_limit(self):
        async def response():
            await asyncio.sleep(10)
            yield b"never"

        reader = asyncio.StreamReader()
        reader.feed_data(b"request")
        clock = asyncio.get_running_loop().time
        started = clock()
        with self.assertRaises(asyncio.TimeoutError):
            await forward_tunnel(reader, self.sink(), self.sink(), response(), timeout=0.05, response_timeout=0.3)
        self.assertGreaterEqual(clock() - started, 0.29)
        self.assertLess(clock() - started, 2)

    async def test_a_quiet_connection_after_its_answer_expires_at_the_idle_limit(self):
        async def response():
            await asyncio.sleep(0.02)
            yield b"answer"
            await asyncio.sleep(10)

        reader = asyncio.StreamReader()
        reader.feed_data(b"request")
        clock = asyncio.get_running_loop().time
        started = clock()
        with self.assertRaises(asyncio.TimeoutError):
            await forward_tunnel(reader, self.sink(), self.sink(), response(), timeout=0.08, response_timeout=5)
        self.assertLess(clock() - started, 1)

    def test_the_container_helper_waits_as_long_as_the_relay(self):
        self.assertIn(f"upstream.settimeout({RESPONSE_TIMEOUT})", PEER)

    async def test_request_half_close_preserves_the_response_drain(self):
        async def response():
            await asyncio.sleep(0.025)
            yield b"trailing response"

        reader = asyncio.StreamReader()
        reader.feed_data(b"request")
        reader.feed_eof()
        output, peer = self.sink(), self.sink()
        await forward_tunnel(reader, output, peer, response(), timeout=0.18)
        peer.write.assert_called_once_with(b"request")
        peer.write_eof.assert_called_once()
        output.write.assert_called_once_with(b"trailing response")

    async def test_response_activity_cannot_extend_the_half_closed_drain(self):
        async def response():
            for _ in range(8):
                await asyncio.sleep(0.035)
                yield b"chunk"

        reader = asyncio.StreamReader()
        reader.feed_eof()
        output, peer = self.sink(), self.sink()
        with self.assertRaises(asyncio.TimeoutError):
            await forward_tunnel(reader, output, peer, response(), timeout=0.18)
        peer.write_eof.assert_called_once()
        self.assertGreater(output.write.call_count, 0)
        self.assertLess(output.write.call_count, 8)


class BridgeDNSTests(unittest.TestCase):
    def exercise(self, addresses, permitted):
        results = [(None, None, None, None, (address, 8443)) for address in addresses]
        arguments = ["helper", "orders", "8443", "172.19.0.0/24", "172.19.0.1", "172.19.0.2"]
        with patch("sys.argv", arguments), patch("socket.getaddrinfo", return_value=results) as resolve, \
                patch("socket.socket") as socket, patch("threading.Thread"), patch("sys.stdout", MagicMock(buffer=io.BytesIO())):
            if permitted:
                connection = socket.return_value.__enter__.return_value
                connection.recv.return_value = b""
                exec(PEER, {})
                connection.connect.assert_called_once_with((addresses[0], 8443))
            else:
                with self.assertRaises(SystemExit):
                    exec(PEER, {})
                socket.assert_not_called()
            self.assertEqual(resolve.call_args.args[0], "orders.")

    def test_mixed_and_multiple_addresses_all_fail_before_dial(self):
        for addresses in ([], ["172.19.0.3", "10.0.0.7"], ["172.19.0.3", "172.19.0.4"], ["172.19.0.1"], ["172.19.0.2"]):
            with self.subTest(addresses=addresses):
                self.exercise(addresses, False)

    def test_identical_repeated_answers_use_one_numeric_address(self):
        self.exercise(["172.19.0.3", "172.19.0.3"], True)
