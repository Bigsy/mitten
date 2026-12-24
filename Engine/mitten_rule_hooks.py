"""Saved rules in All Apps capture (RuleHooks, part of AllAppsBridge).

setRules and its mock bodies, breakpoint holds and the commands that end them, the HTTP/2 streams a
hold watches, and each flow's Map Local, Map Remote, rewrite and simulation actions.
"""
from __future__ import annotations

import collections
from dataclasses import dataclass, replace
from enum import Enum, auto
import json
import os
import time
from typing import TYPE_CHECKING

from mitmproxy import http

from mitten_common import (AUTHORITY, DEFAULT_WEB_PORT, FRAME_LIMIT, SIDES, CommandError, authority_key,
                           connection_tokens, encode_frame, headers, original_url, request_authorities,
                           safe_text, strip_map_headers, system_process)
from mitten_bodies import body
from mitten_conditions import RequestEvidence
from mitten_flow_state import flow_state
from mitten_spool import MockBodyInput, canonical_uuid
from mitten_rules import (HTTP_METHOD, MOCK_REPLY_CHUNK, MockReply, RewriteSkipped, SavedRule, install_map_request_framing,
                          install_mock_reply_transport, mock_response, parse_saved_rules, plain_response,
                          select_saved_rule, valid_exact_rule_url)
from mitten_breakpoints import MockDelay, Pause, breakpoint_edits, breakpoint_snapshot
from mitten_policy import Basis

if TYPE_CHECKING:
    from mitten_simulation_transport import SimulationTransport

MOCK_REPLY_LIMIT = 32 << 20
# Room for a single sliced chunk, HTTP/TLS framing, and transport copies.
MOCK_REPLY_SCRATCH = 8 * MOCK_REPLY_CHUNK
MOCK_DELAY_LIMIT = 16
# A paused flow resumes unchanged after this many seconds.
PAUSE_TIMEOUT = 300.0
PAUSE_LIMIT = 64
SIMULATION_LIMIT = 64
# How often to look for HTTP/2 streams that a client reset while paused.
RESET_POLL = 0.25
# How often forget_stream looks again for a killed or reset stream to drop.
FORGET_POLL = 0.1
MAP_SOURCE_HEADERS = {b"authorization", b"proxy-authorization", b"cookie", b"x-mitten-allow-mock",
                      b"forwarded", b"x-original-host", b"referer", b"host"}
MAP_SAME_SOCKET_ERROR = "The destination shares the source socket address."
MOCK_OPT_IN = "x-mitten-allow-mock"
BREAKPOINT_OUTCOMES = {"resume": "continued", "abort": "aborted", "timeout": "timedOut", "revoked": "revoked",
                       "clientClosed": "clientClosed", "closed": "clientClosed"}


class WebRulePhase(Enum):
    BUFFERED_HEADERS = auto()
    STREAMED_HEADERS = auto()
    EARLY_RESPONSE = auto()
    BUFFERED_REQUEST = auto()
    DEFERRED_REQUEST = auto()
    UNBUFFERED_RESPONSE = auto()
    REQUEST_REWRITE_NOTICE = auto()

    @property
    def uses_header_evidence(self):
        return self in (self.BUFFERED_HEADERS, self.STREAMED_HEADERS, self.EARLY_RESPONSE)


@dataclass(frozen=True)
class ActiveSimulation:
    flow: http.HTTPFlow
    rule: SavedRule
    transport: SimulationTransport
    basis: Basis | None
    routing_basis: tuple | None
    listener_generation: int | None
    target: tuple
    phase: WebRulePhase
    condition_results: dict


def rule_decision(rule, action, phase, outcome):
    """Snapshot a saved rule's identity and matcher shape without retaining the rule or its contents."""
    if type(rule.id) is not str or not canonical_uuid(rule.id.lower()):
        return None
    scope = "development" if rule.app is not None else "executable" if rule.executable_path is not None else "anyApp"
    match = rule.match
    if match.url is not None:
        shape = "exactURL"
    else:
        host = "wildcard" if match.host.startswith("*.") else "host"
        shape = host + ("Prefix" if match.prefix else "Path")
    return dict(id=rule.id, scope=scope, match=shape, action=action, phase=phase, outcome=outcome)


class RuleHooks:
    """AllAppsBridge's saved rules: setRules and its mock bodies, breakpoint holds and the commands that
    end them, the HTTP/2 streams a hold watches, and each flow's Map Local, Map Remote and breakpoint."""

    def __init__(self):
        super().__init__()
        self.saved_rules = ()
        self.rule_generation = 0
        self.saved_rule_bindings = {}
        self.rule_candidate = None
        self.mock_body_input = None
        self.mock_replies = {}
        self.mock_reply_bytes = 0
        self.mock_delays = {}
        self.simulations = {}
        self.simulation_attempts = {}
        self.paused = {}
        self.pause_timeout = PAUSE_TIMEOUT
        self.reset_timer = None

    def open_mock_bodies(self, path, session, presentation_key):
        try:
            self.mock_body_input = MockBodyInput(path, session, presentation_key)
            install_mock_reply_transport()
        except (OSError, ValueError):
            self.mock_body_input = None

    @staticmethod
    def has_mock_file(rules):
        if type(rules) is not list:
            return False
        for row in rules:
            action = row.get("action") if type(row) is dict else None
            mock = action.get("mock") if type(action) is dict else None
            if type(mock) is dict and "bodyFile" in mock:
                return True
        return False

    def set_rules(self, message):
        # Replace the whole rule set. Breakpoint holds keep their already-selected action.
        if self.rule_candidate is not None:
            raise CommandError("busy")
        if "policyRevision" in message:
            self.expect(message, "policyRevision", "rules")
            revision, fields = message["policyRevision"], message["rules"]
            if not self.has_mock_file(fields):
                rules = parse_saved_rules(revision, fields, self.policy)
                self.install_rules(revision, rules)
                return False
            if self.mock_body_input is None:
                raise CommandError("mockBodyUnavailable")
            if type(revision) is not int or revision != self.policy.revision:
                raise CommandError("policyNotInstalled")
            candidate = self.loop.create_task(self.admit_file_rules(message["id"], revision, fields, self.policy))
            # An eager task can finish and clear the candidate before create_task returns.
            if not candidate.done():
                self.rule_candidate = candidate
            return True
        # Only saved rules remain. The retired PID scope's table, rules by key with no policy revision,
        # is refused as a development policy always refused it.
        self.expect(message, "rules")
        raise CommandError("invalidRules")

    async def admit_file_rules(self, ident, revision, fields, policy):
        source = self.mock_body_input

        def verify(directory, owner):
            try:
                rules = parse_saved_rules(revision, fields, policy, allow_files=True)
                candidate = []
                for rule in rules:
                    if self.capture_ending():
                        raise CommandError("captureEnding")
                    if rule.mock is not None and rule.mock.file is not None:
                        rule = replace(rule, mock=rule.mock.materialize(directory, source.key, self.capture_ending))
                    candidate.append(rule)
                return tuple(candidate)
            finally:
                os.close(directory)
                os.close(owner)

        error = None
        try:
            if source is None or self.capture_ending():
                return
            directory = os.dup(source.fd)
            try:
                owner = os.dup(source.owner)
            except OSError:
                os.close(directory)
                raise
            rules = await self.loop.run_in_executor(None, verify, directory, owner)
            if self.admit_command():
                self.install_rules(revision, rules)
        except CommandError as failure:
            error = failure.args[0]
        except OSError:
            error = "mockBodyUnavailable"
        finally:
            self.rule_candidate = None
        if not self.capture_ending():
            self.answer(ident, error)

    def install_rules(self, revision, rules):
        if (self.development_policy or any(rule.app is None for rule in rules)) and revision != self.policy.revision:
            raise CommandError("policyNotInstalled")
        if self.development_policy:
            if any(not self.policy.binding(rule.app, rule.localhost_port) for rule in rules if rule.app is not None):
                raise CommandError("developmentGrantRequired")
        self.saved_rule_bindings = {(rule.app, rule.localhost_port): self.policy.apps[rule.app]
                                    for rule in rules if rule.app is not None}
        previous = {rule.id: rule for rule in self.saved_rules}
        # Keep one saturated counter per enabled limited rule. An unchanged publication is
        # the same activation; a replacement or acknowledged removal starts a new one. The
        # optional series also distinguishes edits coalesced back to identical settings.
        self.simulation_attempts = {
            rule.id: self.simulation_attempts.get(rule.id, 0) if previous.get(rule.id) == rule else 0
            for rule in rules if rule.enabled and rule.simulation is not None and rule.simulation.attempt_limit is not None
        }
        if self.saved_rules != rules:
            self.rule_generation += 1
        self.saved_rules = rules
        for hold in tuple(self.mock_delays.values()):
            if self.published_mock_delay(hold) is None:
                self.finish_mock_delay(hold.flow.id)
        for active in tuple(self.simulations.values()):
            winner = (self.select_web_rule_for_admission(active.flow, active.target, phase=active.phase,
                                                         simulation_eligible=True,
                                                         condition_evidence=active.condition_results)
                      if self.any_app_rule_target(active.flow) is not None else None)
            if winner != active.rule:
                self.cancel_simulation(active.flow.id)

    def resume_flow(self, message):
        edited = "edits" in message
        if "request" in message or "response" in message:
            raise CommandError("editsUnsupported")
        flow_id = self.paused_flow(message, *(["edits"] if edited else []))
        if edited:
            pause = self.paused[flow_id]
            updated = breakpoint_edits(pause, message["edits"])
            setattr(pause.flow, pause.phase, updated)
            self.emit_breakpoint_message(pause.flow, pause.phase)
        self.release(flow_id, "resume")

    def abort_flow(self, message):
        self.release(self.paused_flow(message), "abort", abort=True)

    def paused_flow(self, message, *fields):
        self.expect(message, "flowID", "phase", *fields)
        flow_id, phase = message["flowID"], message["phase"]
        if type(flow_id) is not str or type(phase) is not str or phase not in SIDES:
            raise CommandError("invalidCommand")
        pause = self.paused.get(flow_id)
        # A late command can name a pause that timed out, ended or moved to the next phase.
        if pause is None or pause.phase != phase:
            raise CommandError("notPaused")
        return flow_id

    def pause(self, flow, phase):
        # A hold the user cannot see would stall the app: flows started while paused are never held.
        if self.silent(flow):
            return
        if phase not in self.hold_phases(flow) or flow.id in self.paused:
            return
        # A streamed response has already reached the client, and a mocked one is already the
        # rule's chosen reply. Neither pauses.
        if phase == "response" and (flow.response.stream or flow_state(flow).mocked):
            return
        if len(self.paused) >= PAUSE_LIMIT:
            self.send("diagnostic", category="pauseLimit")
            return
        fields = dict(flowID=flow.id, phase=phase, expires=time.time() + self.pause_timeout)
        selected = flow_state(flow).breakpoint
        decision = rule_decision(selected[0], "breakpoint", phase, "held") if selected is not None else None
        if decision is not None:
            fields["ruleDecision"] = decision
        snapshot = self.hold_snapshot(flow, phase, fields)
        flow.intercept()
        timer = self.loop.call_later(self.pause_timeout, self.release, flow.id, "timeout")
        self.paused[flow.id] = Pause(flow, phase, timer, snapshot, decision)
        self.watch_held_streams()
        self.send("paused", **fields)
        return True

    def hold_phases(self, flow):
        """The phases selected by the saved rule, while the flow is eligible to be held."""
        if self.capture_ending() or self.policy is None or self.policy.paused:
            return ()
        selected = flow_state(flow).breakpoint
        if selected is None:
            return ()
        rule, grant = selected
        if rule.app is None:
            if rule not in self.saved_rules or (rule.executable_path is not None
                    and rule.executable_path != self.client_info(flow.client_conn.id).verified_executable):
                return ()
            return {phase for phase in rule.phases if self.any_app_hold_eligible(flow, phase)}
        if (not self.development_breakpoint_granted(self.installing_policy or self.policy, flow, rule, grant)
                or self.published_action(rule.app, rule.localhost_port, grant, rule.pending_action()) is None
                or self.development_app(flow.client_conn) != rule.app):
            return ()
        return {phase for phase in rule.phases if (
            self.rule_eligible(flow) if phase == "request" else self.buffered_origin_response(flow))}

    @staticmethod
    def development_breakpoint_granted(policy, flow, rule, grant):
        port = rule.localhost_port
        return (policy.development and policy.binding(rule.app, port) and policy.apps.get(rule.app) == grant
                and (port is None or flow.request.scheme == "http" or policy.localhost_https))

    def cancel_revoked_breakpoints(self, policy):
        for pause in tuple(self.paused.values()):
            selected = flow_state(pause.flow).breakpoint
            if selected is not None:
                rule, grant = selected
                info = self.client_info(pause.flow.client_conn.id)
                if (rule.app is not None and not self.development_breakpoint_granted(policy, pause.flow, rule, grant)
                        or rule.app is None and self.watch_routed(info) and not self.watch_granted(info, policy)):
                    self.release(pause.flow.id, "revoked", abort=True)

    def hold_snapshot(self, flow, phase, fields):
        """The held message for a saved breakpoint's paused event, cut to what fits in one frame."""
        snapshot = breakpoint_snapshot(flow, phase)
        fields["hold"] = snapshot
        event = self.envelope("paused", **fields)
        if encode_frame(event) is None and "body" in snapshot:
            snapshot.pop("body")
            snapshot["bodyProblem"] = "The complete body does not fit the breakpoint message."
        if encode_frame(event) is None:
            snapshot = dict(method=snapshot["method"], url=safe_text(snapshot["url"], 512),
                            problem="The complete start line or headers do not fit the breakpoint message.")
            fields["hold"] = snapshot
        return snapshot

    def release(self, flow_id, reason, abort=False):
        pause = self.paused.pop(flow_id, None)
        if pause is None:
            return None
        pause.timer.cancel()
        self.stop_watching_held_streams()
        if pause.snapshot is not None and not self.disconnected:
            self.store_body(pause.flow, pause.phase, getattr(pause.flow, pause.phase))
            if pause.phase == "response" and (abort or reason == "clientClosed"):
                # The pinned layer can end an already completed response without another error hook.
                failure = "Connection killed." if abort else "Client disconnected while the response was paused."
                self.send_error(pause.flow, time.time(), failure)
        # Resume first: kill alone does not wake a hook that waits for resume.
        pause.flow.resume()
        if abort and pause.flow.killable:
            pause.flow.kill()
            if reason == "revoked" and not pause.flow.request.is_http2:
                self.close_writer_after_kill(pause.flow.client_conn)
        if abort or reason == "clientClosed":
            self.loop.call_later(FORGET_POLL, self.forget_stream, pause.flow)
        fields = dict(flowID=flow_id, phase=pause.phase, reason=reason)
        outcome = ("stoppedAborted" if abort else "stopped") if reason == "stop" else BREAKPOINT_OUTCOMES.get(reason)
        if pause.decision is not None and outcome is not None:
            fields["ruleDecision"] = dict(pause.decision, outcome=outcome)
        self.send("released", **fields)
        return pause

    def drop_rules(self):
        self.cancel_mock_delays()
        self.cancel_simulations()
        self.simulation_attempts.clear()
        if self.saved_rules:
            self.rule_generation += 1
        self.saved_rules = ()

    def http_stream(self, flow):
        """Find the pinned runtime's HttpLayer and HttpStream for a flow, or None. Read only."""
        try:
            root = getattr(self.connection_handler(flow.client_conn), "layer", None)
            # The regular proxy records its HTTP layer on the context instead of a child attribute.
            pending = [root, *getattr(getattr(root, "context", None), "layers", ())]
            seen = set()
            while pending:
                layer = pending.pop()
                if layer is None or id(layer) in seen:
                    continue
                seen.add(id(layer))
                if type(layer).__name__ == "HttpLayer":
                    streams = getattr(layer, "streams", None)
                    if isinstance(streams, dict):
                        for stream in list(streams.values()):
                            if getattr(stream, "flow", None) is flow:
                                return layer, stream
                            # A CONNECT tunnel forks the context below its outer HTTP stream.
                            child = getattr(stream, "child_layer", None)
                            if child is not None:
                                pending.append(child)
                    continue
                pending += [getattr(layer, "child_layer", None), getattr(layer, "layer", None)]
        except Exception:
            # Anything unexpected leaves the pause to its timeout.
            pass
        return None

    def stream_reset(self, flow):
        # The pinned HTTP/2 layer queues a client's stream reset behind the paused hook and
        # runs no hook for it. check_killed reads the same queue once the flow resumes.
        # Anything but the pinned shape, a deque of events, leaves this flow to its timeout.
        found = self.http_stream(flow)
        queue = getattr(found[1], "_paused_event_queue", None) if found else None
        if not isinstance(queue, collections.deque):
            return False
        return any(type(event).__name__ == "RequestProtocolError" for event in list(queue))

    def watch_resets(self):
        self.reset_timer = None
        try:
            for flow_id, pause in list(self.paused.items()):
                try:
                    reset = self.stream_reset(pause.flow)
                except Exception:
                    reset = False
                if reset:
                    self.release(flow_id, "clientClosed")
            for hold in tuple(self.mock_delays.values()):
                try:
                    closed = not hold.flow.client_conn.connected or self.stream_reset(hold.flow)
                except Exception:
                    closed = True
                if closed:
                    self.finish_mock_delay(hold.flow.id)
        finally:
            self.watch_held_streams()

    def watch_held_streams(self):
        if (self.paused or self.mock_delays) and not self.disconnected and self.reset_timer is None:
            self.reset_timer = self.loop.call_later(RESET_POLL, self.watch_resets)

    def stop_watching_held_streams(self):
        if not self.paused and not self.mock_delays and self.reset_timer is not None:
            self.reset_timer.cancel()
            self.reset_timer = None

    def forget_stream(self, flow, attempts=50):
        # The pinned runtime drops a stream from HttpLayer.streams only when its response
        # completes, so a killed or reset stream would keep its flow and bodies for the life
        # of an HTTP/2 connection. Once the stream has errored it ignores every event, and the
        # layer already skips events for streams it has dropped, so drop it as DropStream would.
        found = self.http_stream(flow)
        if found is None:
            return
        layer, stream = found
        stream_id = getattr(stream, "stream_id", None)
        if type(stream_id) is not int:
            # Not the pinned shape: leave the table to the runtime.
            return
        if getattr(getattr(stream, "client_state", None), "__name__", "") == "state_errored":
            if layer.streams.get(stream_id) is stream:
                del layer.streams[stream_id]
        elif attempts:
            self.loop.call_later(FORGET_POLL, self.forget_stream, flow, attempts - 1)

    @staticmethod
    def map_request_form(request):
        return request.first_line_format != "absolute" or request.is_http2

    @staticmethod
    def condition_evidence(flow, *, at_headers):
        evidence = flow_state(flow).condition_evidence
        if evidence is None:
            evidence = flow_state(flow).condition_evidence = RequestEvidence(flow.request)
        if not at_headers:
            evidence.complete(flow.request)
        return evidence

    @staticmethod
    def pending_conditions(flow):
        evidence = flow_state(flow).condition_evidence
        return evidence is not None and any(result is None for result in evidence.results.values())

    @staticmethod
    def needs_header_action(rule):
        return rule is not None and (rule.mapped_origin is not None or rule.simulation is not None
                                     and rule.simulation.upload_bytes_per_second is not None)

    def select_web_rule_for_admission(self, flow, target, *, phase, simulation_eligible,
                                      condition_evidence=None, allow_pending=False):
        rule = self.select_web_rule(flow, target, phase=phase, simulation_eligible=simulation_eligible,
                                    condition_evidence=condition_evidence, allow_pending=allow_pending)
        if (rule is not None and (rule.mapped_origin or rule.simulation) and self.development_policy
                and phase in (WebRulePhase.BUFFERED_HEADERS, WebRulePhase.DEFERRED_REQUEST)):
            scoped = self.development_rule(flow, at_headers=phase.uses_header_evidence,
                                           condition_evidence=condition_evidence, allow_pending=allow_pending)
            if scoped is not None and scoped[3] is not None:
                return None
        return rule

    def apply_web_header_rule(self, flow, target, *, simulation_eligible):
        if flow_state(flow).simulation_winner:
            return
        buffered = not flow.request.stream
        phase = WebRulePhase.BUFFERED_HEADERS if buffered else WebRulePhase.STREAMED_HEADERS
        rule = self.select_web_rule_for_admission(flow, target, phase=phase, simulation_eligible=simulation_eligible)
        # Routing and upload pacing must be decided at headers. Otherwise an unresolved
        # higher-priority condition can reserve the buffered request's body-time decision.
        if buffered and not self.needs_header_action(rule):
            reserve = rule is not None and rule.conditions is not None and rule.simulation is None
            if self.pending_conditions(flow):
                possible = self.select_web_rule_for_admission(flow, target, phase=phase,
                                                               simulation_eligible=simulation_eligible,
                                                               allow_pending=True)
                reserve |= possible != rule
            if reserve:
                state = flow_state(flow)
                state.deferred_generation = self.rule_generation
                state.deferred_simulation = simulation_eligible
                return
        if rule is None:
            return
        if rule.simulation is not None:
            self.start_simulation(flow, rule, target=target, phase=phase)
        elif rule.mapped_origin is not None:
            self.map_remote(flow, rule)

    def simulation_eligible(self, flow):
        policy = self.installing_policy or self.policy
        if (policy is None or policy.paused or self.policy.paused or self.capture_ending()
                or getattr(flow.client_conn, "transport_protocol", None) != "tcp"):
            return False
        if self.is_listener(flow.client_conn) and not self.listener_client_current(flow.client_conn):
            return False
        request = flow.request
        if getattr(request, "http_version", None) not in ("HTTP/1.0", "HTTP/1.1", "HTTP/2.0"):
            return False
        from mitten_simulation_transport import supports_simulation

        if not supports_simulation(flow):
            return False
        if not self.simulation_system_granted(flow.client_conn, policy):
            return False
        routing_basis = self.web_rule_routing_basis(flow)
        if routing_basis is not None and not self.simulation_route_granted(routing_basis, policy):
            return False
        if request.scheme == "https":
            basis = self.intercepted.get(flow.client_conn.id)
            return basis is not None and self.still_granted(basis, policy)
        return True

    def simulation_system_granted(self, client, policy):
        path = self.client_info(client.id).verified_executable
        return (policy.system or path is None or not system_process(path)
                or self.watch_granted(self.client_info(client.id), policy))

    @staticmethod
    def simulation_route_granted(basis, policy):
        kind, identity, entry = basis
        if entry is None:
            return False
        if kind == "watchedPort":
            return identity in policy.watched_ports
        if kind == "inspectionApp":
            return policy.inspection_apps.get(identity) == entry
        return identity in policy.https_apps and policy.apps.get(identity) == entry

    def start_simulation(self, flow, rule, *, target, phase):
        from mitten_simulation_transport import SimulationTransport, attach_simulation

        # Selection stays latched after release, capacity rejection or recovery. No later phase
        # may pick another action. Assign the attempt in admission order, before attachment
        # or any asynchronous transport work.
        state = flow_state(flow)
        state.simulation_winner = True
        state.early_response_rule = None
        evidence = state.take("condition_evidence")
        results = {} if evidence is None else dict(evidence.results)
        limit = rule.simulation.attempt_limit
        if limit is not None:
            attempt = min(self.simulation_attempts[rule.id] + 1, limit + 1)
            self.simulation_attempts[rule.id] = attempt
            state.simulation_attempt = attempt
            if attempt > limit:
                self.record_simulation_outcome(flow, rule, "passedThrough")
                return
        if len(self.simulations) >= SIMULATION_LIMIT:
            self.reject_simulation(flow, rule, "Network simulation capacity reached.")
            return

        def is_valid():
            active = self.simulations.get(flow.id)
            return (active is not None and not self.capture_ending()
                    and self.simulation_access_granted(active, self.installing_policy or self.policy))

        def outcome(value):
            if flow.id in self.simulations:
                self.record_simulation_outcome(flow, rule, value)

        def finished():
            self.simulations.pop(flow.id, None)

        transport = SimulationTransport(rule.simulation, is_valid, outcome, finished)
        basis = self.intercepted.get(flow.client_conn.id) if flow.request.scheme == "https" else None
        generation = self.listener_generation if self.is_listener(flow.client_conn) else None
        self.simulations[flow.id] = ActiveSimulation(flow, rule, transport, basis,
                                                      self.web_rule_routing_basis(flow), generation, target,
                                                      phase, results)
        if not attach_simulation(flow, transport):
            finished()
            self.reject_simulation(flow, rule, "Network simulation is unavailable for this transport.")

    def reject_simulation(self, flow, rule, reason):
        from mitten_simulation_transport import abort_simulation

        self.record_simulation_outcome(flow, rule, "unavailable")
        abort_simulation(flow, reason)

    def record_simulation_outcome(self, flow, rule, outcome):
        if self.capture_ending() or self.silent(flow):
            return
        previous = flow_state(flow).rule_decision
        if previous is not None and (previous["outcome"] != "simulated" or outcome == "simulated"):
            return
        self.record_rule_decision(flow, rule, "simulation", outcome)
        flow_state(flow).simulation_evidence = rule.simulation.evidence()
        # A paced reply may still be draining after its response hook. Record a late cancellation on the same row.
        if flow_state(flow).simulation_head_sent:
            self.send("request", flowID=flow.id, **self.rule_decision_fields(flow))

    def cancel_simulation(self, flow_id, *, abort=False):
        active = self.simulations.get(flow_id)
        if active is not None:
            active.transport.cancel(abort=abort or active.rule.simulation.mode != "shape")

    def cancel_simulations(self, client_id=None, *, abort=False):
        for active in tuple(self.simulations.values()):
            if client_id is None or active.flow.client_conn.id == client_id:
                self.cancel_simulation(active.flow.id, abort=abort)

    def cancel_revoked_simulations(self, policy):
        for active in tuple(self.simulations.values()):
            revoked = not self.simulation_access_granted(active, policy)
            if revoked or policy.paused:
                self.cancel_simulation(active.flow.id, abort=revoked)

    def simulation_access_granted(self, active, policy):
        client = active.flow.client_conn
        if not self.simulation_system_granted(client, policy):
            return False
        if active.routing_basis is not None and not self.simulation_route_granted(active.routing_basis, policy):
            return False
        if active.basis is not None and (self.intercepted.get(client.id) != active.basis
                                         or not self.still_granted(active.basis, policy)):
            return False
        return (active.listener_generation is None
                or active.listener_generation == self.listener_generation and self.active_listener(client))

    def development_requestheaders(self, flow):
        """Choose the saved rule for a scoped localhost request at its headers, applying Map Remote there.
        Returns the Map Remote binding for the request event, or None."""
        localhost_port = self.client_info(flow.client_conn.id).localhost_port
        if not localhost_port or not self.development_request_eligible(flow):
            return None
        selected = self.development_rule(flow, request_eligible=not flow.request.stream, at_headers=True)
        if selected is None:
            return None
        map_binding = None
        app, port, grant, rule = selected
        if (not flow.request.stream and not self.needs_header_action(rule)
                and self.pending_conditions(flow)):
            possible = self.development_rule(flow, at_headers=True, allow_pending=True)
            if possible != selected:
                flow_state(flow).deferred_generation = self.rule_generation
                flow_state(flow).deferred_scoped = (app, port, grant)
                # Preserve an eligible header-only response rule for early streamed responses.
                if rule is not None and "response" in rule.phases:
                    flow_state(flow).breakpoint = (rule, grant)
                return grant["developmentCode"]["cdHash"] if self.map_request_form(flow.request) else None
        if self.map_request_form(flow.request):
            map_binding = grant["developmentCode"]["cdHash"]
            if rule and rule.mapped_origin:
                self.map_remote(flow, rule, localhost_basis=("localhostHTTP", app, (grant, port)))
        if not flow_state(flow).mapped:
            flow_state(flow).selected_rule = (app, port, grant, rule.pending_action() if rule else None)
            # A buffered response can arrive while a streamed request is still uploading.
            if rule is not None and "response" in rule.phases:
                flow_state(flow).breakpoint = (rule, grant)
        return map_binding

    def web_rule_action_eligible(self, flow, rule, phase, *, simulation_eligible):
        if rule.simulation is not None and not simulation_eligible:
            return False
        if phase in (WebRulePhase.BUFFERED_HEADERS, WebRulePhase.STREAMED_HEADERS):
            if rule.mapped_origin is not None:
                return self.map_request_form(flow.request)
            if phase is WebRulePhase.BUFFERED_HEADERS or rule.simulation is not None:
                return True
        elif phase is WebRulePhase.BUFFERED_REQUEST:
            return True
        elif phase is WebRulePhase.DEFERRED_REQUEST:
            return not self.needs_header_action(rule)
        elif phase is WebRulePhase.REQUEST_REWRITE_NOTICE:
            return rule.rewrite is not None and rule.rewrite.phase == "request"
        # At headers an origin can already reply to a streamed upload. Its response
        # rules also take precedence over a skipped request rewrite at the body hook.
        return "response" in rule.phases or rule.rewrite is not None and rule.rewrite.phase == "response"

    def select_web_rule(self, flow, target, *, phase, simulation_eligible=False,
                        condition_evidence=None, allow_pending=False):
        method, url, scheme, host, port, path = target
        head = method.upper() == b"HEAD"
        executable = self.client_info(flow.client_conn.id).verified_executable
        if condition_evidence is None:
            condition_evidence = lambda: self.condition_evidence(flow, at_headers=phase.uses_header_evidence)
        candidates = (rule for rule in self.saved_rules if rule.app is None and rule.enabled
                      and (rule.executable_path is None or rule.executable_path == executable)
                      and not (head and rule.mock and rule.mock.body)
                      and rule.match.matches(method, url, scheme, host, port, path)
                      and self.web_rule_action_eligible(flow, rule, phase, simulation_eligible=simulation_eligible)
                      and rule.condition_matches(condition_evidence, allow_pending=allow_pending))
        # An executable match takes priority. max preserves saved order on ties.
        return max(candidates, key=lambda rule: (rule.executable_path is not None, rule.match.priority), default=None)

    def any_app_rule_target(self, flow):
        """Target evidence for a request All Apps already sees in the clear."""
        client, request = flow.client_conn, flow.request
        info = self.clients.get(client.id)
        if (info is None or info.localhost_port is not None and not self.watch_granted(info) or self.capture_ending()
                or not self.development_request_eligible(flow) or not HTTP_METHOD.fullmatch(request.data.method)
                or not self.any_app_transport_granted(flow)):
            return None
        authorities = set()
        for authority in request_authorities(request):
            key = authority_key(authority)
            if key is None:
                return None
            port = AUTHORITY.fullmatch(authority)["port"]
            authorities.add((key, int(port) if port else DEFAULT_WEB_PORT[request.scheme]))
        if len(authorities) != 1:
            return None
        url = original_url(request)
        try:
            encoded = url.encode("utf-8")
        except UnicodeEncodeError:
            return None
        if len(encoded) > FRAME_LIMIT or not valid_exact_rule_url(url):
            return None
        host, port = authorities.pop()
        return request.data.method, encoded, request.scheme, host, port, request.data.path.partition(b"?")[0]

    def any_app_transport_granted(self, flow):
        client = flow.client_conn
        if flow.request.scheme == "https":
            basis = self.intercepted.get(client.id)
            return client.tls and basis is not None and self.still_granted(basis)
        return flow.request.scheme == "http" and not client.tls

    def any_app_hold_eligible(self, flow, phase):
        if not self.any_app_transport_granted(flow):
            return False
        if phase == "request":
            return self.rule_eligible(flow)
        return self.buffered_origin_response(flow)

    def rewrite_fields(self, flow, rule, phase, snapshot):
        """Build the final event and commit an edit only while it can be captured and explained."""
        policy = self.installing_policy or self.policy
        if self.silent(flow) or self.capture_ending() or policy is None or policy.paused or self.policy.paused:
            return snapshot(flow)
        rewrite = rule.rewrite
        original = getattr(flow, phase)
        decision = rule_decision(rule, "rewrite", phase, "rewritten")
        try:
            if self.is_listener(flow.client_conn) and not self.listener_client_current(flow.client_conn):
                raise RewriteSkipped("ruleRevoked")
            if (rule not in self.saved_rules or not self.mock_delay_granted(
                    policy, flow, None, None, None, self.intercepted.get(flow.client_conn.id),
                    rule.executable_path, self.web_rule_routing_basis(flow))):
                raise RewriteSkipped("ruleRevoked")
            updated, evidence = rewrite.prepare(original, flow.request.data.method)
            setattr(flow, phase, updated)
            committed = False
            try:
                fields = dict(snapshot(flow), ruleDecision=decision, rewriteEvidence=evidence)
                # The normal encoder can truncate a snapshot. Require the complete final one for a rewrite.
                frame = json.dumps(self.envelope(phase, **fields), separators=(",", ":"), ensure_ascii=False)
                if len(frame.encode("utf-8")) > FRAME_LIMIT and "timing" in fields:
                    del fields["timing"]
                    frame = json.dumps(self.envelope(phase, **fields), separators=(",", ":"), ensure_ascii=False)
                if (fields.get("urlTruncated") or fields[phase].get("headersTruncated")
                        or len(frame.encode("utf-8")) > FRAME_LIMIT):
                    raise RewriteSkipped("tooLarge")
                with self.gate:
                    committed = not self.capture_ending()
                if committed:
                    return fields
            finally:
                if not committed:
                    setattr(flow, phase, original)
            return snapshot(flow)
        except RewriteSkipped as problem:
            # A skipped decision quotes no traffic and never includes a partial change.
            fields = snapshot(flow)
            evidence = dict(phase=phase, kind=rewrite.kind, name=rewrite.name, reason=str(problem))
            return dict(fields, ruleDecision=dict(decision, outcome="skipped"), rewriteEvidence=evidence)

    @staticmethod
    def buffered_origin_response(flow):
        response = flow.response
        return (response is not None and not response.stream and response.raw_content is not None
                and not response.trailers and not flow_state(flow).mocked)

    @staticmethod
    def rule_eligible(flow):
        """Whether a rule may act on the request at its body hook. Streamed uploads can already have
        reached the origin by then."""
        return (not flow.request.stream and flow.request.raw_content is not None
                and flow.request.path.startswith("/") and flow.request.scheme in ("http", "https")
                and flow.request.first_line_format != "authority" and not flow.request.trailers
                and not flow.request.headers.get("upgrade") and flow.request.method != "CONNECT")

    def development_request(self, flow, selected, *, deferred=None, deferred_scoped=None):
        # A development client opts in per request, including each retry, when its rule is chosen.
        binding = None
        if self.rule_eligible(flow):
            # Ordinary web routes retain the existing body-time decision. A
            # scoped request shares its earlier decision with Map Remote.
            if deferred_scoped is not None or not self.client_info(flow.client_conn.id).localhost_port:
                if deferred_scoped is not None:
                    # Discard the provisional header-time response decision after complete evaluation.
                    flow_state(flow).breakpoint = None
                if deferred is not None and deferred != self.rule_generation:
                    return None, True
                selected = self.development_rule(flow)
                if deferred_scoped is not None and (selected is None or selected[:3] != deferred_scoped):
                    return None, True
            elif selected is not None:
                app, port, grant, action = selected
                selected = None
                if self.development_app(flow.client_conn) == app:
                    # Keep the earlier winner only while that exact action is
                    # still published. Never switch a buffered request to a
                    # different rule after its headers have been admitted.
                    rule = self.published_action(app, port, grant, action)
                    selected = (app, port, grant, rule)
            if selected is not None:
                binding = self.apply_development_rule(flow, selected)
                return binding, binding is not None and selected[3] is not None
        return binding, False

    @staticmethod
    def development_request_eligible(flow):
        request = flow.request
        return (getattr(flow, "error", None) is None and request.path.startswith("/")
                and request.scheme in DEFAULT_WEB_PORT and request.first_line_format != "authority"
                and request.method.upper() != "CONNECT" and "upgrade" not in request.headers
                and b"upgrade" not in connection_tokens(request.headers.fields))

    def development_rule(self, flow, *, request_eligible=True, at_headers=False,
                         condition_evidence=None, allow_pending=False):
        request = flow.request
        info = self.client_info(flow.client_conn.id)
        if (request.headers.get_all(MOCK_OPT_IN) != ["1"] or info.domain_only
                or not request.host.isascii() or any(not authority.isascii() for authority in request_authorities(request))
                or not HTTP_METHOD.fullmatch(request.data.method)):
            return None
        app = self.development_app(flow.client_conn)
        if not app:
            return None
        url = original_url(request)
        try:
            if len(url.encode("utf-8")) > FRAME_LIMIT:
                return None
        except UnicodeEncodeError:
            return None
        localhost_port = info.localhost_port
        grant = self.policy.apps[app]
        rule = None
        if self.saved_rule_bindings.get((app, localhost_port)) == grant and not self.capture_ending():
            authority = request.host_header
            host, port = request.host, request.port
            if authority:
                parts = AUTHORITY.fullmatch(authority)
                host = authority_key(authority)
                port = int(parts["port"]) if parts and parts["port"] else None
            candidates = self.saved_rules
            if condition_evidence is None:
                condition_evidence = lambda: self.condition_evidence(flow, at_headers=at_headers)
            if not request_eligible:
                candidates = (rule for rule in candidates if rule.mapped_origin or "response" in rule.phases)
            rule = select_saved_rule(candidates, self.policy, app, self.policy.binding(app, localhost_port),
                                     method=request.data.method,
                                     url=url, scheme=request.scheme, host=host, port=port, path=request.data.path,
                                     localhost_port=localhost_port, condition_evidence=condition_evidence,
                                     allow_pending=allow_pending)
        return app, localhost_port, grant, rule

    def apply_development_rule(self, flow, selected):
        app, port, grant, rule = selected
        if self.policy.apps.get(app) != grant:
            return None
        if (rule is not None and not self.capture_ending()
                and self.saved_rule_bindings.get((app, port)) == grant):
            if rule.mock:
                self.apply_saved_mock(flow, rule, grant)
            elif rule.phases:
                flow_state(flow).breakpoint = (rule, grant)
        return grant["developmentCode"]["cdHash"]

    def published_action(self, app, port, grant, action):
        if action is None or self.saved_rule_bindings.get((app, port)) != grant:
            return None
        return next((rule for rule in self.saved_rules if rule.id == action[0] and rule.enabled
                     and rule.app == app and rule.localhost_port == port and rule.pending_action() == action), None)

    def apply_rule_mock(self, flow, rule):
        mock = rule.mock
        prepared = True
        if mock.file is not None:
            prepared = self.apply_file_mock(flow, mock)
        else:
            flow.response = mock_response(mock.status, mock.body, list(mock.headers),
                                          head=flow.request.data.method.upper() == b"HEAD")
        flow_state(flow).mocked = True
        self.record_rule_decision(flow, rule, "mock", "prepared" if prepared else "unavailable")

    def apply_saved_mock(self, flow, rule, grant=None):
        if rule.mock.delay_ms:
            self.hold_mock(flow, rule, grant)
        else:
            self.apply_rule_mock(flow, rule)

    def record_rule_decision(self, flow, rule, action, outcome):
        # Only the visible All Apps request/response/error frames report the decision.
        if not self.silent(flow) and (decision := rule_decision(rule, action, "request", outcome)) is not None:
            flow_state(flow).rule_decision = decision

    @staticmethod
    def rule_decision_fields(flow):
        state = flow_state(flow)
        decision = state.rule_decision
        if decision is None:
            return {}
        fields = {"ruleDecision": decision}
        if (evidence := state.simulation_evidence) is not None:
            fields["simulationEvidence"] = evidence
            if (attempt := state.simulation_attempt) is not None:
                fields["simulationAttempt"] = attempt
        return fields

    def mock_delay_granted(self, policy, flow, app, port, grant, basis=None, executable=None, routing_basis=None):
        # Recheck the authorization that admitted this hold, never a competing grant.
        # This only narrows an already eligible request; it does not authorize interception.
        if routing_basis is not None:
            kind, identity, entry = routing_basis
            if entry is None:
                return False
            if kind == "watchedPort":
                if identity not in policy.watched_ports:
                    return False
            elif kind == "inspectionApp":
                if policy.inspection_apps.get(identity) != entry:
                    return False
            elif identity not in policy.https_apps or policy.apps.get(identity) != entry:
                return False
        if app is not None:
            if (not policy.development or not policy.binding(app, port) or policy.apps.get(app) != grant
                    or port is not None and flow.request.scheme == "https" and not policy.localhost_https):
                return False
        elif executable is not None and self.client_info(flow.client_conn.id).verified_executable != executable:
            return False
        if flow.request.scheme == "http":
            return not flow.client_conn.tls
        if (flow.request.scheme != "https" or not flow.client_conn.tls or basis is None
                or self.intercepted.get(flow.client_conn.id) != basis):
            return False
        kind, value, binding = basis
        if kind == "app":
            return (policy.apps.get(value) == binding and value in policy.https_apps
                    and value not in self.changed_development_apps
                    if isinstance(binding, dict) else policy.binding(value) == binding)
        if kind == "localhost":
            entry, local_port = binding
            return (policy.localhost_https and policy.localhost_ports.get(value) == local_port
                    and policy.apps.get(value) == entry)
        if kind == "service":
            return policy.services.get(value) == binding
        if kind == "inspectionApp":
            return policy.inspection_apps.get(value) == binding
        return kind == "domain" and value in policy.https_domains

    def published_mock_delay(self, hold):
        if hold.app is not None:
            return self.published_action(hold.app, hold.port, hold.grant, hold.action)
        return next((rule for rule in self.saved_rules if rule.enabled and rule.app is None
                     and rule.executable_path == hold.executable and rule.pending_action() == hold.action), None)

    def hold_mock(self, flow, rule, grant):
        try:
            self.start_mock_delay(flow, rule, grant)
        except Exception:
            if flow.id in self.mock_delays:
                self.finish_mock_delay(flow.id)
            else:
                self.abort_mock_delay(flow)

    def web_rule_routing_basis(self, flow):
        info = self.client_info(flow.client_conn.id)
        if self.watch_granted(info):
            return "watchedPort", info.localhost_port, True
        if info.localhost_port is None and (identity := info.origin.get("grant")):
            # The provider can route nonstandard remote ports under a separate app
            # inspection grant. Check that stamped authorization even for plaintext,
            # and even when TLS was inspected under an independent host approval.
            entry = (self.policy.inspection_apps if self.policy.development else self.policy.apps).get(identity)
            path = info.origin.get("path")
            if (entry is not None and (info.origin.get("team") != entry["binding"] or not path
                    or not (path == entry.get("executable")
                            or any(path.startswith(root + "/") for root in entry.get("roots", ()))))):
                entry = None
            return "inspectionApp" if self.policy.development else "app", identity, entry
        return None

    def start_mock_delay(self, flow, rule, grant):
        basis = self.intercepted.get(flow.client_conn.id) if flow.request.scheme == "https" else None
        routing_basis = self.web_rule_routing_basis(flow)
        if not self.mock_delay_granted(self.installing_policy or self.policy, flow, rule.app, rule.localhost_port,
                                       grant, basis, rule.executable_path, routing_basis) or self.capture_ending():
            self.abort_mock_delay(flow)
            return
        if len(self.mock_delays) >= MOCK_DELAY_LIMIT:
            flow.response = plain_response(503, b"Map Local response delay capacity reached. Try again.")
            flow_state(flow).mocked = True
            self.record_rule_decision(flow, rule, "mock", "unavailable")
            self.send("diagnostic", category="mockDelayCapacity")
            return
        flow.intercept()
        timer = self.loop.call_later(rule.mock.delay_ms / 1000, self.finish_mock_delay, flow.id, True)
        self.mock_delays[flow.id] = MockDelay(flow, rule.app, rule.localhost_port, grant, rule.pending_action(),
                                            timer, basis, rule.executable_path, routing_basis)
        self.watch_held_streams()

    def finish_mock_delay(self, flow_id, expired=False):
        hold = self.mock_delays.pop(flow_id, None)
        if hold is None:
            return
        hold.timer.cancel()
        self.stop_watching_held_streams()
        flow = hold.flow
        try:
            rule = self.published_mock_delay(hold) if expired else None
            if (rule is not None and not self.capture_ending() and flow.live and flow.client_conn.connected
                    and getattr(flow, "error", None) is None and not self.stream_reset(flow)
                    and self.mock_delay_granted(self.installing_policy or self.policy, flow, hold.app, hold.port,
                                               hold.grant, hold.basis, hold.executable, hold.routing_basis)
                    and (hold.app is None or self.development_app(flow.client_conn) == hold.app)):
                # Order reply installation and resume against the reader's control-loss latch.
                # The body is already in memory. Socket I/O and signature checks stay outside the gate.
                with self.gate:
                    if not self.capture_ending():
                        self.apply_rule_mock(flow, rule)
                        flow.response.timestamp_start = time.time()
                        flow.resume()
                        return
        except Exception:
            # No failed preparation may leave an intercepted request to resume upstream,
            # or a partial synthetic reply reported as a successful mock.
            reply = self.mock_replies.get(flow.id)
            if reply is not None:
                reply.release()
            flow.response = None
            flow_state(flow).mocked = False
            flow_state(flow).rule_decision = None
        self.abort_mock_delay(flow)

    def abort_mock_delay(self, flow):
        # Wake the hook and mark it killed in one event-loop turn. The pinned layer then
        # closes HTTP/1 or resets HTTP/2 before it can create an upstream connection.
        flow.resume()
        if flow.killable:
            flow.kill()
        if flow.request.is_http2:
            self.loop.call_later(FORGET_POLL, self.forget_stream, flow)
        else:
            self.close_writer_after_kill(flow.client_conn)

    def cancel_revoked_mock_delays(self, policy):
        for hold in tuple(self.mock_delays.values()):
            if not self.mock_delay_granted(policy, hold.flow, hold.app, hold.port, hold.grant,
                                           hold.basis, hold.executable, hold.routing_basis):
                self.finish_mock_delay(hold.flow.id)

    def cancel_mock_delays(self, client_id=None):
        for hold in tuple(self.mock_delays.values()):
            if client_id is None or hold.flow.client_conn.id == client_id:
                self.finish_mock_delay(hold.flow.id)

    def map_remote(self, flow, rule, *, localhost_basis=None):
        # This request's early route is final and no condition evaluation can follow.
        state = flow_state(flow)
        state.condition_evidence = None
        request = flow.request
        origin = rule.mapped_origin
        state.original_url = original_url(request)
        state.mapped = origin
        path = rule.destination_path
        if path is not None:
            state.mapped_path = path.decode("ascii")
        if not request.is_http2 and "trailer" in request.headers:
            # The pinned HTTP/1 reader cannot parse trailer fields.
            state.map_error = "Map Remote does not support HTTP/1 trailers."
            self.record_rule_decision(flow, rule, "mapRemote", "rejected")
            flow.kill()
            return
        # The pinned layer keys its pool by address and TLS, and can inherit the
        # transparent source SNI for an equal address. Keep those routes apart.
        if flow.server_conn.address == (origin.host, origin.port):
            state.map_error = MAP_SAME_SOCKET_ERROR
            self.record_rule_decision(flow, rule, "mapRemote", "rejected")
            flow.kill()
            return
        if localhost_basis is not None:
            self.intercepted.setdefault(flow.client_conn.id, localhost_basis)
        strip_map_headers(request, MAP_SOURCE_HEADERS, forwarded=True)
        request.data.host, request.data.port = origin.host, origin.port
        request.scheme = origin.scheme
        request.host_header = origin.authority
        if path is not None:
            _, delimiter, query = request.data.path.partition(b"?")
            request.data.path = path + delimiter + query
        if request.is_http2 and "content-length" not in request.headers:
            # Pinned HTTP/1 conversion preserves transfer encoding but cannot
            # infer an unknown length from HTTP/2 DATA. Omit this synthetic field
            # at the HTTP/2 writer when the destination also negotiates HTTP/2.
            install_map_request_framing()
            request._mitten_map_chunked = True
            request.headers["transfer-encoding"] = "chunked"
        self.record_rule_decision(flow, rule, "mapRemote", "routed")

    def apply_file_mock(self, flow, mock):
        from mitmproxy.proxy.layers.http._http2 import Http2Server

        charge = len(mock.body) + MOCK_REPLY_SCRATCH
        handler = self.connection_handler(flow.client_conn)
        found = self.http_stream(flow)
        full = charge > MOCK_REPLY_LIMIT - self.mock_reply_bytes
        if full or handler is None or found is None or flow.client_conn.transport_protocol != "tcp":
            flow.response = plain_response(503, b"Map Local response unavailable. Try again.")
            if full:
                self.send("diagnostic", category="mockReplyCapacity")
            return False
        layer, stream = found
        connection = layer.connections.get(flow.client_conn)
        h2 = connection if isinstance(connection, Http2Server) else None
        reply = MockReply(self, flow, mock.body, handler, h2, stream.stream_id, charge)
        self.mock_replies[flow.id] = reply
        self.mock_reply_bytes += charge
        flow._mitten_mock_reply = reply
        flow.response = http.Response.make(mock.status, mock.body, mock.headers)
        return True

    def emit_breakpoint_message(self, flow, phase):
        if phase == "request":
            self.send("request", **self.request_fields(flow), request={**headers(flow.request), "body": body(flow.request)})
            return
        self.send_response(flow)
