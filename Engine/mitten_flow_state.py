"""What the addon has decided about a flow as it moves through mitmproxy's hooks (FlowState)."""


class FlowState:
    """One flow's progress. The slots make a misspelt field an error rather than a decision never made."""

    __slots__ = ("hidden", "refused", "stream_end", "stream_terminated", "stream_revoked", "connection_timing",
                 "project_provisional", "project_admitted", "any_app_target", "condition_evidence",
                 "deferred_generation", "deferred_scoped", "deferred_simulation", "selected_rule",
                 "early_response_rule", "breakpoint", "request_rewrite_done", "response_rewrite", "mocked",
                 "rule_decision", "original_url", "mapped", "mapped_path", "map_error", "simulation_winner",
                 "simulation_head_sent", "simulation_evidence", "simulation_attempt")

    def __init__(self):
        # Started while capture was paused: it sends no events and keeps no body.
        self.hidden = False
        # Answered by Mitten itself, never forwarded.
        self.refused = False

        # The format and byte count of a followed response, reported when it completes.
        self.stream_end = None
        self.stream_terminated = False
        # Its inspection grant went away while it streamed.
        self.stream_revoked = False
        self.connection_timing = None

        # Local project: the credential passed at the request head, then the whole request was admitted.
        self.project_provisional = None
        self.project_admitted = False

        # Any App rules can apply to this flow.
        self.any_app_target = False
        self.condition_evidence = None
        # A rule needs the buffered body: the rule generation it was considered under, the development grant
        # and whether a simulation was still possible.
        self.deferred_generation = None
        self.deferred_scoped = None
        self.deferred_simulation = False
        # The development rule chosen at the request head.
        self.selected_rule = None
        # Acts if the origin answers before a streamed upload reaches the request hook.
        self.early_response_rule = None
        # The rule that pauses this flow, and the grant it was published under.
        self.breakpoint = None
        self.request_rewrite_done = False
        self.response_rewrite = None
        self.mocked = False
        self.rule_decision = None

        # Map Remote: the URL the client asked for, and where the request went instead.
        self.original_url = None
        self.mapped = None
        self.mapped_path = None
        self.map_error = None

        self.simulation_winner = False
        self.simulation_head_sent = False
        self.simulation_evidence = None
        self.simulation_attempt = None

    def take(self, name):
        """Read a pending decision and clear it, so only one hook acts on it."""
        value = getattr(self, name)
        setattr(self, name, None)
        return value

    def clear_deferred(self):
        self.deferred_generation = None
        self.deferred_scoped = None
        self.deferred_simulation = False


def flow_state(flow):
    state = flow.__dict__.get("_mitten_state")
    if state is None:
        state = flow._mitten_state = FlowState()
    return state
