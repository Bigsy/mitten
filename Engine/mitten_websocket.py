"""Bounded WebSocket capture and controls for All Apps and the Proxy Listener."""
from __future__ import annotations

import asyncio
import base64
import codecs
from collections import defaultdict
from contextlib import suppress
from dataclasses import dataclass, field
import time

from mitten_common import CommandError, client_transport, patch_once, safe_text
from mitten_spool import FLOW_ID

WEBSOCKET_LIMIT = 16 * 1024
WEBSOCKET_REASON_LIMIT = 512
WEBSOCKET_TIMEOUT = 30.0
# A queued send must become ineligible before the app's five-second command timeout.
WEBSOCKET_SEND_TIMEOUT = 4.0
WEBSOCKET_CONTROL_LIMIT = 64
# While a blocking message hook is waiting, the pinned layer queues peer events.
WEBSOCKET_QUEUE_BYTES = 256 * 1024
WEBSOCKET_QUEUE_EVENTS = 32


def websocket_payload(kind, payload):
    if kind not in ("text", "binary") or type(payload) is not str:
        raise CommandError("invalidCommand")
    if len(payload) > 4 * ((WEBSOCKET_LIMIT + 2) // 3):
        raise CommandError("tooLarge")
    try:
        raw = base64.b64decode(payload, validate=True)
        if kind == "text":
            raw.decode("utf-8")
    except ValueError:
        raise CommandError("invalidPayload") from None
    if len(raw) > WEBSOCKET_LIMIT:
        raise CommandError("tooLarge")
    return raw


def websocket_snapshot(message, sequence, original_size=None):
    snapshot = dict(kind="text" if message.is_text else "binary", sequence=sequence, timestamp=message.timestamp,
                    fromClient=message.from_client, byteCount=len(message.content),
                    payload=base64.b64encode(message.content[:WEBSOCKET_LIMIT]).decode("ascii"),
                    injected=message.injected, edited=original_size is not None, dropped=message.dropped)
    if original_size is not None:
        snapshot["originalByteCount"] = original_size
    return snapshot


@dataclass
class WebSocketQueue:
    command: object
    byte_count: int
    event_count: int
    finished: asyncio.Event = field(default_factory=asyncio.Event)
    pressured: bool = False
    release: object = None

    def stop_holding(self):
        if not self.pressured:
            self.pressured = True
            if self.release is not None:
                self.release()

    def finish(self):
        flow = self.command.flow
        if getattr(flow, "mitten_websocket_queue", None) is self:
            del flow.mitten_websocket_queue
        self.finished.set()


def install_websocket_relay(queues):
    """Adapt the pinned WebSocket layer for bounded holds, edits, injection and payload cleanup."""
    from mitmproxy.proxy import events
    from mitmproxy.proxy.layers import websocket
    from mitmproxy.proxy.mode_servers import ProxyConnectionHandler
    from wsproto import ConnectionState
    from wsproto.events import TextMessage

    fragmentizer = websocket.Fragmentizer
    layer = websocket.WebsocketLayer
    original_fragment = fragmentizer.__call__
    original_relay = layer.relay_messages
    original_event = layer.handle_event
    original_dispatch = ProxyConnectionHandler.server_event

    def handle_event(self, event):
        client_id = self.flow.client_conn.id
        if (queue := queues.get(client_id)) is not None:
            if isinstance(event, events.CommandCompleted) and event.command is queue.command:
                queues.pop(client_id).finish()
            elif isinstance(event, events.ConnectionClosed):
                queue.stop_holding()
        if getattr(event, "mitten_admit", None) is not None and event.flow is self.flow:
            event.mitten_routed = True
        for command in original_event(self, event):
            if isinstance(command, (websocket.WebsocketStartHook, websocket.WebsocketMessageHook,
                                    websocket.WebsocketEndHook)):
                pending = self._paused_event_queue
                byte_count = sum(len(item.data) for item in pending if isinstance(item, events.DataReceived))
                queue = WebSocketQueue(command, byte_count, len(pending))
                queues[client_id] = self.flow.mitten_websocket_queue = queue
            yield command

    async def dispatch(self, event):
        if isinstance(event, events.ConnectionClosed):
            # The pinned reader closes its writer *after* dispatching EOF. If parked here
            # it can be cancelled by the queued Close reply and skip transport cleanup.
            # Release the hold and let the layer queue EOF in order behind earlier data.
            if (queue := queues.get(self.client.id)) is not None:
                queue.stop_holding()
        elif isinstance(event, events.DataReceived):
            # Gate before the proxy's event lock. The hook completion must be able to take that lock
            # and drain bounded queued input before we deliver more input to the protocol layers.
            size = len(event.data)
            while (queue := queues.get(self.client.id)) is not None:
                if (not queue.pressured and queue.event_count < WEBSOCKET_QUEUE_EVENTS
                        and queue.byte_count + size <= WEBSOCKET_QUEUE_BYTES):
                    queue.event_count += 1
                    queue.byte_count += size
                    break
                queue.stop_holding()
                try:
                    await queue.finished.wait()
                except asyncio.CancelledError:
                    # A queued Close can cancel the opposite reader here. The pinned
                    # reader only handles cancellation inside read() and drain_writers().
                    # Never close a newer transport or a synthetic dispatcher's socket.
                    transport = client_transport(event.connection, self)
                    if transport is not None and transport.handler is asyncio.current_task():
                        self.transports.pop(event.connection)
                        if transport.writer is not None:
                            with suppress(OSError):
                                transport.writer.close()
                    raise
        await original_dispatch(self, event)

    def fragments(self, content):
        if not self.is_text:
            yield from original_fragment(self, content)
            return
        # The pinned fragmenter reuses byte lengths for edits of the same size and otherwise
        # splits at 4000 bytes. An edit can place a UTF-8 character across either boundary.
        if len(content) == sum(self.fragment_lengths):
            lengths = self.fragment_lengths[:-1]
        else:
            lengths = (self.FRAGMENT_SIZE for _ in range(self.FRAGMENT_SIZE, len(content), self.FRAGMENT_SIZE))
        decode = codecs.getincrementaldecoder("utf-8")()
        offset = 0
        for length in lengths:
            end = offset + length
            yield TextMessage(decode.decode(content[offset:end]), message_finished=False)
            offset = end
        yield TextMessage(decode.decode(content[offset:], final=True), message_finished=True)

    def relay(self, event):
        admit = getattr(event, "mitten_admit", None)
        error = "notLive"
        try:
            if admit is None:
                yield from original_relay(self, event)
                return
            message = event.message
            destination = self.server_ws if message.from_client else self.client_ws
            if admit(event, self.flow) and destination.state == ConnectionState.OPEN:
                self.flow.websocket.messages.append(message)
                yield websocket.WebsocketMessageHook(self.flow)
                if not message.dropped and admit(event, self.flow) and destination.state == ConnectionState.OPEN:
                    for part in fragmentizer([], message.is_text)(message.content):
                        yield destination.send2(part)
                    error = None
        finally:
            # Later addons still read messages[-1] during the hook. Once the pinned layer has
            # finished forwarding this event, release even a large last message on an idle socket.
            self.flow.websocket.messages.clear()
            if admit is not None:
                event.mitten_finish(event, error)

    restore = tuple(filter(None, (
        patch_once(fragmentizer, "__call__", fragments),
        patch_once(layer, "relay_messages", relay),
        patch_once(layer, "handle_event", handle_event),
        patch_once(ProxyConnectionHandler, "server_event", dispatch),
    )))

    def uninstall():
        for queue in queues.values():
            queue.finish()
        queues.clear()
        for restore_patch in reversed(restore):
            restore_patch()

    return uninstall


@dataclass
class WebSocketSession:
    flow: object
    sequence: int = 0
    releasing: bool = False


@dataclass
class WebSocketControl:
    from_client: bool
    timer: asyncio.TimerHandle
    sequence: int | None = None
    hold: asyncio.Future | None = None
    message: object = None
    command_id: str | None = None


class WebSocketHooks:
    def __init__(self):
        super().__init__()
        self.websockets = {}
        self.websocket_clients = defaultdict(set)
        self.websocket_controls = {}
        self.websocket_sends = {}
        self.websocket_queues = {}
        self.websocket_relay_restore = None

    def websocket_start(self, flow):
        if self.websocket_visible(flow):
            self.websockets[flow.id] = WebSocketSession(flow)
            self.websocket_clients[flow.client_conn.id].add(flow.id)
            self.send("websocket", flowID=flow.id, webSocket=dict(kind="open", sequence=0, timestamp=time.time()))

    async def websocket_message(self, flow):
        # mitmproxy appends before each hook and forwards from its own reference after the hook.
        # Its flow only needs the newest message, even when Mitten has no visible row for it.
        messages = flow.websocket.messages
        message = messages[-1]
        del messages[:-1]
        session = self.websockets.get(flow.id)
        if session is None:
            return
        if getattr(message, "mitten_injected", False):
            # Mitten's own injected messages are recorded when the pinned layer has actually queued them.
            return
        session.sequence += 1
        if not self.websocket_visible(flow):
            return
        sequence = session.sequence
        control = self.websocket_controls.get(flow.id)
        original_size = None
        command_id = None
        if control is not None and control.from_client == message.from_client and not message.injected:
            queue = getattr(flow, "mitten_websocket_queue", None)
            if queue is not None and queue.pressured:
                self.settle_websocket_control(flow.id)
            else:
                replacement, dropped, command_id = await self.hold_websocket_message(flow, session, control, message, queue)
                connected = flow.id in self.websockets
                if not connected:
                    message.drop()
                if not connected or not self.websocket_visible(flow):
                    if command_id is not None:
                        self.answer(command_id, "notLive")
                    return
                if dropped:
                    message.drop()
                elif replacement is not None and replacement != message.content:
                    original_size = len(message.content)
                    message.content = replacement
        send = self.send if original_size is not None or message.dropped or message.injected else self.send_optional
        send("websocket", flowID=flow.id, webSocket=websocket_snapshot(message, sequence, original_size))
        if command_id is not None:
            self.answer(command_id)

    async def hold_websocket_message(self, flow, session, control, message, queue):
        control.timer.cancel()
        control.timer = self.loop.call_later(WEBSOCKET_TIMEOUT, self.expire_websocket_control, flow.id)
        control.sequence = session.sequence
        control.message = message
        control.hold = self.loop.create_future()
        if queue is not None:
            queue.release = lambda: self.expire_websocket_control(flow.id)
        try:
            self.send("websocketControl", flowID=flow.id, state="held",
                      webSocket=websocket_snapshot(message, control.sequence), expires=time.time() + WEBSOCKET_TIMEOUT)
            return await control.hold
        except asyncio.CancelledError:
            if control.command_id is not None:
                self.answer(control.command_id, "notLive")
            raise
        finally:
            if queue is not None:
                queue.release = None
            session.releasing = False
            if self.websocket_controls.get(flow.id) is control:
                self.websocket_controls.pop(flow.id)
                control.timer.cancel()

    def websocket_end(self, flow):
        self.close_websocket(flow.id, peer_details=self.websocket_visible(flow))
        flow.websocket.messages.clear()

    def close_websocket(self, flow_id, *, peer_details=False):
        session = self.websockets.pop(flow_id, None)
        if session is None:
            return
        flow = session.flow
        flow_ids = self.websocket_clients[flow.client_conn.id]
        flow_ids.remove(flow_id)
        if not flow_ids:
            del self.websocket_clients[flow.client_conn.id]
        self.settle_websocket_control(flow_id)
        if (send := self.websocket_sends.get(flow_id)) is not None:
            self.finish_websocket_injection(send, "notLive")
        socket = flow.websocket
        fields = dict(kind="close", sequence=session.sequence + 1, timestamp=socket.timestamp_end or time.time())
        if peer_details and socket.close_code is not None:
            fields["code"] = int(socket.close_code)
        if peer_details and socket.close_reason is not None:
            fields["reason"] = safe_text(socket.close_reason, WEBSOCKET_REASON_LIMIT)
        self.send("websocket", flowID=flow_id, webSocket=fields)

    def close_websocket_client(self, client_id, *, peer_details=False):
        # Client teardown can cancel the hook before its HookCompleted event. Use the
        # existing disconnect callback so file-backed mocks still own handle_hook.
        if queue := self.websocket_queues.pop(client_id, None):
            queue.finish()
        for flow_id in tuple(self.websocket_clients.get(client_id, ())):
            flow = self.websockets[flow_id].flow
            self.close_websocket(flow_id, peer_details=peer_details and self.websocket_visible(flow))

    def websocket_control(self, command):
        self.expect(command, "flowID", "webSocket")
        flow_id, fields = command["flowID"], command["webSocket"]
        if type(flow_id) is not str or not FLOW_ID.fullmatch(flow_id) or type(fields) is not dict:
            raise CommandError("invalidCommand")
        action = fields.get("action")
        keys = fields.keys()
        if action == "send":
            valid = keys == {"action", "fromClient", "kind", "payload"} and type(fields["fromClient"]) is bool
        elif action == "arm":
            valid = keys == {"action", "fromClient"} and type(fields["fromClient"]) is bool
        elif action == "cancel":
            valid = keys == {"action"}
        elif action in ("resume", "drop"):
            plain = keys == {"action", "sequence"}
            edit = action == "resume" and keys in ({"action", "sequence", "payload"},
                                                   {"action", "sequence", "kind", "payload"})
            valid = (plain or edit) and type(fields["sequence"]) is int and fields["sequence"] > 0
        else:
            valid = False
        if not valid:
            raise CommandError("invalidCommand")
        session = self.websockets.get(flow_id)
        if session is None or not self.websocket_live(session.flow):
            raise CommandError("notLive")
        control = self.websocket_controls.get(flow_id)
        if action == "send":
            if session.releasing or (control is not None and control.hold is not None):
                raise CommandError("busy")
            raw = websocket_payload(fields["kind"], fields["payload"])
            self.send_websocket_message(session.flow, command["id"], fields["fromClient"], fields["kind"], raw)
            return True
        elif action == "arm":
            if session.releasing or control is not None or len(self.websocket_controls) >= WEBSOCKET_CONTROL_LIMIT:
                raise CommandError("busy")
            timer = self.loop.call_later(WEBSOCKET_TIMEOUT, self.expire_websocket_control, flow_id)
            self.websocket_controls[flow_id] = WebSocketControl(fields["fromClient"], timer)
            self.send("websocketControl", flowID=flow_id, state="armed")
        elif action == "cancel":
            if control is None or control.hold is not None:
                raise CommandError("notArmed")
            self.settle_websocket_control(flow_id)
        else:
            if control is None or control.sequence != fields["sequence"] or control.hold.done():
                raise CommandError("notHeld")
            replacement = None
            if "payload" in fields:
                if len(control.message.content) > WEBSOCKET_LIMIT:
                    raise CommandError("bodyLocked")
                kind = "text" if control.message.is_text else "binary"
                if fields.get("kind", kind) != kind:
                    raise CommandError("invalidCommand")
                replacement = websocket_payload(kind, fields["payload"])
            self.settle_websocket_control(flow_id, replacement=replacement, dropped=action == "drop",
                                          command_id=command["id"])
            return True

    def websocket_live(self, flow):
        return (flow.live and flow.websocket.timestamp_end is None
                and flow.client_conn.connected and flow.server_conn.connected and self.websocket_visible(flow))

    def expire_websocket_control(self, flow_id):
        if not self.capture_ending():
            self.settle_websocket_control(flow_id)

    def settle_websocket_control(self, flow_id, *, replacement=None, dropped=False, announce=True, command_id=None):
        control = self.websocket_controls.pop(flow_id, None)
        if control is None:
            return
        control.timer.cancel()
        if control.hold is not None and not control.hold.done():
            if (session := self.websockets.get(flow_id)) is not None:
                session.releasing = True
            control.command_id = command_id
            control.hold.set_result((replacement, dropped, command_id))
        if announce:
            self.send("websocketControl", flowID=flow_id, state="idle")

    def fence_websocket_controls(self):
        # When a policy is accepted, revoke pending sends and fail open any holds immediately.
        for flow_id in self.websocket_controls.keys() | self.websocket_sends.keys():
            if not self.websocket_visible(self.websockets[flow_id].flow):
                if (send := self.websocket_sends.get(flow_id)) is not None:
                    self.finish_websocket_injection(send, "notLive")
                self.settle_websocket_control(flow_id)

    def release_websocket_controls(self, *, abort=False):
        clients = set()
        for session in self.websockets.values():
            flow_id = session.flow.id
            control = self.websocket_controls.get(flow_id)
            if session.releasing or (control is not None and control.hold is not None):
                clients.add(session.flow.client_conn.id)
            if abort and control is not None and control.message is not None:
                control.message.drop()
            self.settle_websocket_control(flow_id, announce=False)
        for event in list(self.websocket_sends.values()):
            self.finish_websocket_injection(event, "notLive")
        return clients

    def send_websocket_message(self, flow, command_id, from_client, kind, payload):
        from mitmproxy.proxy.layers.websocket import WebSocketMessageInjected
        from mitmproxy.websocket import WebSocketMessage
        from wsproto.frame_protocol import Opcode

        if flow.id in self.websocket_sends or len(self.websocket_sends) >= WEBSOCKET_CONTROL_LIMIT:
            raise CommandError("busy")
        handler = self.connection_handler(flow.client_conn)
        if handler is None:
            raise CommandError("notLive")
        opcode = Opcode.TEXT if kind == "text" else Opcode.BINARY
        message = WebSocketMessage(opcode, from_client, payload, injected=True)
        message.mitten_injected = True
        event = WebSocketMessageInjected(flow, message)
        event.mitten_id = command_id
        event.mitten_handler = handler
        event.mitten_admit = self.admit_websocket_injection
        event.mitten_finish = self.finish_websocket_injection
        event.mitten_routed = False
        event.mitten_timer = self.loop.call_later(WEBSOCKET_SEND_TIMEOUT, self.finish_websocket_injection, event, "notLive")
        self.websocket_sends[flow.id] = event
        self.loop.create_task(self.dispatch_websocket_injection(event))

    async def dispatch_websocket_injection(self, event):
        routed = False
        try:
            if self.admit_websocket_injection(event, event.flow):
                await event.mitten_handler.server_event(event)
                routed = event.mitten_routed
        except OSError:
            pass
        finally:
            if not routed:
                self.finish_websocket_injection(event, "notLive")

    def admit_websocket_injection(self, event, flow):
        if event.flow is not flow or self.websocket_sends.get(flow.id) is not event or not self.websocket_live(flow):
            return False
        target = flow.server_conn if event.message.from_client else flow.client_conn
        transport = client_transport(target, event.mitten_handler)
        return transport is not None and transport.writer is not None and not transport.writer.is_closing()

    def finish_websocket_injection(self, event, error):
        flow_id = event.flow.id
        if self.websocket_sends.get(flow_id) is not event:
            return
        del self.websocket_sends[flow_id]
        event.mitten_timer.cancel()
        if error is None:
            session = self.websockets[flow_id]
            session.sequence += 1
            self.send("websocket", flowID=flow_id, webSocket=websocket_snapshot(event.message, session.sequence))
        self.answer(event.mitten_id, error)
