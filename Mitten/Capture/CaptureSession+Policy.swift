import CryptoKit
import Foundation

extension CaptureSession {
    #if DEBUG
    /// The hidden acceptance hook may seed revision 1 at Start (MittenAcceptancePolicy, a file path).
    nonisolated static let acceptancePolicyKey = "MittenAcceptancePolicy"
    #endif

    /// Revision 1: empty, or the acceptance hook's file. A startup seed must carry every grant's saved
    /// binding: it is read again at every Start, so resolving it from the code on disk would let a
    /// different team's build inherit the grant.
    nonisolated static func initialPolicy(defaults: UserDefaults = .standard) throws -> CapturePolicyDocument {
        #if DEBUG
        if let path = defaults.string(forKey: acceptancePolicyKey), !path.isEmpty {
            return try AcceptancePolicy.read(URL(fileURLWithPath: path), revision: 1, requireBindings: true)
        }
        #endif
        return DevelopmentHTTPSGrants(defaults: defaults).policy()
    }

    /// Writes revision 1 for the engine (policy.json) and its routing part for the extension (routing.json),
    /// both 0600 in the run's private directory. Returns their paths and the routing file's SHA-256.
    nonisolated static func writePolicyFiles(_ policy: CapturePolicyDocument, in directory: URL) throws
        -> (policy: String, routing: String, digest: String) {
        let routing = try policy.routing()
        guard routing.count <= CapturePolicyDocument.routingLimit else {
            throw CapturePolicyDocument.Problem(message: "The capture routes exceed the \(ByteSize.text(CapturePolicyDocument.routingLimit)) routing limit.")
        }
        let files = [("policy.json", try policy.encoded()), ("routing.json", routing)]
        var paths: [String] = []
        do {
            for (name, data) in files {
                let path = directory.appendingPathComponent(name).path
                let handle = try PrivateFS.createExclusive(path)
                paths.append(path)
                try handle.write(contentsOf: data)
                try handle.close()
            }
        } catch {
            // Never leave a partial policy behind.
            for path in paths { unlink(path) }
            throw error
        }
        let digest = SHA256.hash(data: routing).hex()
        return (paths[0], paths[1], digest)
    }

    struct PolicyRequest {
        let intent: PolicyIntent
        let whileAdmitted: (() -> Bool)?
        let result: CheckedContinuation<PolicyOutcome, Never>
    }

    final class PolicyBatch {
        var run: Run
        var document: CapturePolicyDocument
        let confirmed: CapturePolicyDocument
        var requests: [PolicyRequest]

        init(run: Run, document: CapturePolicyDocument, confirmed: CapturePolicyDocument, requests: [PolicyRequest]) {
            self.run = run
            self.document = document
            self.confirmed = confirmed
            self.requests = requests
        }
    }

    /// A settled revision for rule publication. Capture may be live on a confirmed revision
    /// while later observation or consent intents still need an answer.
    var rulePublicationRevision: Int? {
        guard !recoveringPolicy, policyBatch == nil else { return nil }
        return currentPolicy?.revision
    }

    func dismissPolicyError() { policyError = nil }

    var pausePending: Bool {
        currentPolicy?.paused != desiredPolicy?.paused ||
            policyBatch.map { $0.document.paused != currentPolicy?.paused } == true
    }

    var systemVisibilityPending: Bool {
        currentPolicy?.system != desiredPolicy?.system ||
            policyBatch.map { $0.document.system != currentPolicy?.system } == true
    }

    func setPaused(_ paused: Bool) async -> PolicyOutcome {
        await applyPolicy(.pause(paused))
    }

    func setShowSystemProcesses(_ show: Bool) async -> PolicyOutcome {
        await applyPolicy(.showSystemProcesses(show))
    }

    /// Submits a change to the policy owner. Requests use the last confirmed document as their base.
    /// A recovered update returns its installed revision only after the replacement run is ready.
    func applyPolicy(_ intent: PolicyIntent, whileAdmitted: (() -> Bool)? = nil) async -> PolicyOutcome {
        guard currentPolicy != nil || recoveringPolicy else { return .unavailable("Start capture first.") }
        invalidateRuleGroupReview()
        if let origin = configuredTerminal.origin, var next = currentPolicy {
            intent.apply(to: &next)
            if next.paused || next.development != true || !next.httpsDomains.contains(origin.host) {
                configuredTerminal.stop()
            }
        }
        // Close setup access when withdrawal is requested, before waiting
        // for engine acknowledgement. Resuming cannot restore old consent.
        if let access = cliAccess, let origin = access.clientSetupOrigin, var next = currentPolicy {
            intent.apply(to: &next)
            if next.paused || next.development != true || !next.httpsDomains.contains(origin.host) {
                access.revoke()
            }
        }
        policyError = nil
        return await withCheckedContinuation { result in
            policyQueue.append(PolicyRequest(intent: intent, whileAdmitted: whileAdmitted, result: result))
            refreshDesiredPolicy()
            sendNextPolicy()
        }
    }

    private func refreshDesiredPolicy() {
        guard var desired = policyBatch?.document ?? currentPolicy else {
            desiredPolicy = nil
            return
        }
        for request in policyQueue { request.intent.apply(to: &desired) }
        desiredPolicy = desired
    }

    private func sendNextPolicy() {
        guard policyBatch == nil, let current = run, let control = current.control, let confirmed = currentPolicy else { return }
        while !policyQueue.isEmpty {
            let request = policyQueue.removeFirst()
            guard request.whileAdmitted?() != false else {
                request.result.resume(returning: .superseded)
                continue
            }
            var next = confirmed
            request.intent.apply(to: &next)
            if next == confirmed {
                request.result.resume(returning: .installed(revision: confirmed.revision))
                continue
            }
            next.revision += 1
            do {
                try next.validate()
            } catch {
                policyError = error.localizedDescription
                request.result.resume(returning: .refused(error.localizedDescription))
                continue
            }
            let batch = PolicyBatch(run: current, document: next, confirmed: confirmed, requests: [request])
            policyBatch = batch
            refreshDesiredPolicy()
            Task { await installPolicy(batch, with: control) }
            return
        }
        refreshDesiredPolicy()
        recoveringPolicy = false
        publishSavedRules()
    }

    private func installPolicy(_ batch: PolicyBatch, with control: EngineControl) async {
        guard policyBatch === batch else { return }
        let result: PolicyOutcome
        let current = batch.run
        do {
            try await control.setPolicy(batch.document)
            result = .installed(revision: batch.document.revision)
        } catch ControlError.rejected("providerTimeout") {
            guard policyBatch === batch else { return }
            cancelPolicyRequests(with: .providerTimeout)
            if case .proxyListener = current.mode { finish(current, issue: Self.listenerProblem(nil)) }
            else { finish(current, issue: Self.policyTimeoutIssue) }
            return
        } catch ControlError.rejected(let reason) {
            result = .refused(reason)
        } catch ControlError.queueFull, ControlError.unsent {
            result = .unavailable("Mitten could not send the capture change. Try again.")
        } catch ControlError.oversized {
            result = .refused("The policy exceeds the command limit.")
        } catch {
            guard policyBatch === batch else { return }
            if case .proxyListener = current.mode {
                cancelPolicyRequests(with: .unavailable("The proxy listener could not confirm its policy. Start it again."))
                finish(current, issue: Self.listenerProblem(nil))
                return
            }
            recoveringPolicy = true
            if run === current, !current.ended { finish(current) }
            else if run == nil { restartPolicy(after: current) }
            return
        }
        guard policyBatch === batch else { return }
        guard run === current, !current.ended else {
            cancelPolicyRequests(with: .stopped)
            return
        }
        switch result {
        case .installed: confirmPolicy(batch.document, in: current)
        case .refused(let reason): policyError = "Mitten could not apply the capture change (\(reason))."
        case .unavailable(let reason): policyError = reason
        default: break
        }
        policyBatch = nil
        batch.requests[0].result.resume(returning: result)
        sendNextPolicy()
    }

    /// Called only after the old engine and its socket have settled. Fold queued intent
    /// into the new seed so recovery cannot restore older observation settings or grants.
    func restartPolicy(after current: Run) {
        guard recoveringPolicy, let batch = policyBatch, batch.run === current else { return }
        if batch.requests.contains(where: { $0.whileAdmitted?() == false }) {
            batch.document = batch.confirmed
        }
        batch.document.revision = 1
        for request in policyQueue {
            guard request.whileAdmitted?() != false else {
                request.result.resume(returning: .superseded)
                continue
            }
            var candidate = batch.document
            request.intent.apply(to: &candidate)
            do {
                try candidate.validate()
                batch.document = candidate
                batch.requests.append(request)
            } catch {
                policyError = error.localizedDescription
                request.result.resume(returning: .refused(error.localizedDescription))
            }
        }
        policyQueue.removeAll()
        refreshDesiredPolicy()
        startAllApps(allowExtensionInstallation: false, recovery: batch)
    }

    func confirmStartingPolicy(_ current: Run) {
        if let policy = current.policy { confirmPolicy(policy, in: current, recoveredFrom: policyBatch?.confirmed) }
        if current.recoveringPolicy, let batch = policyBatch {
            policyBatch = nil
            for request in batch.requests {
                guard var requested = current.policy else {
                    request.result.resume(returning: .stopped)
                    continue
                }
                request.intent.apply(to: &requested)
                request.result.resume(returning: requested == current.policy ? .installed(revision: 1) : .superseded)
            }
        }
        sendNextPolicy()
    }

    private func confirmPolicy(_ policy: CapturePolicyDocument, in current: Run, recoveredFrom: CapturePolicyDocument? = nil) {
        let previous = currentPolicy ?? recoveredFrom
        currentPolicy = policy
        discardInactiveGuidedHTTPS()
        retireRulesWithChangedGrants(from: previous, to: policy, in: current)
    }

    func cancelPolicyRequests(with outcome: PolicyOutcome) {
        let requests = (policyBatch?.requests ?? []) + policyQueue
        policyBatch = nil
        policyQueue.removeAll()
        desiredPolicy = nil
        policyError = nil
        recoveringPolicy = false
        for request in requests { request.result.resume(returning: outcome) }
    }

    static let policyTimeoutIssue = CaptureIssue(
        message: "Mitten Network Extension did not confirm a policy change, so capture stopped and every app now connects directly.",
        action: .retry)
}
