import Foundation
import Observation

enum JSONFieldAvailability: Equatable {
    case arriving, reading, empty, unavailable, incomplete, limit, whole

    var label: String? {
        switch self {
        case .arriving: "Waiting for the response body…"
        case .reading: "Waiting for the complete body…"
        case .empty: "The body is empty"
        case .unavailable: "Body text is unavailable"
        case .incomplete: "The body text is incomplete"
        case .limit: "Body text exceeds the inspector’s decoding or size limit"
        case .whole: nil
        }
    }

    static func resolve(message: MessageSnapshot, arriving: Bool, reading: Bool, state: BodyPane.State) -> Self {
        if arriving { return .arriving }
        if message.stored?.released == true || message.stored?.opaqueDelivery == true { return .unavailable }
        if reading && (state == .idle || state == .loading) { return .reading }
        if case .loaded(let body) = state {
            if body.complete && body.fallback == nil && (body.exhausted || body.moreThan != nil
                || (body.total ?? 0) > BodyLoader.textLimit && body.shown >= BodyLoader.textLimit) { return .limit }
            guard body.isWhole else { return .incomplete }
            guard let text = body.text else { return .unavailable }
            return text.isEmpty ? .empty : .whole
        }
        if message.harBody == .empty || message.body?.kind == .empty { return .empty }
        guard let preview = message.retainedPreview, preview.kind == .text, let text = preview.text else { return .unavailable }
        if message.effectiveStreamPreview != nil || preview.truncated == true { return .incomplete }
        if preview.size > BodyLoader.textLimit { return .limit }
        return text.isEmpty ? .empty : .whole
    }

    /// A live publication check. Other header and row updates leave the current representation in use.
    static func sameRepresentation(_ lhs: MessageSnapshot, _ rhs: MessageSnapshot) -> Bool {
        guard lhs.retainedPreview == rhs.retainedPreview, lhs.harBody == rhs.harBody,
              lhs.effectiveStreamPreview == rhs.effectiveStreamPreview,
              (lhs.stored?.released == true) == (rhs.stored?.released == true),
              (lhs.stored?.opaqueDelivery == true) == (rhs.stored?.opaqueDelivery == true) else { return false }
        if lhs.body?.kind == .text, lhs.body?.truncated != true {
            // The whole preview is already decoded. A late Content-Type header can repeat its MIME.
            return mime(of: lhs) == mime(of: rhs)
        }
        return lhs.stored == rhs.stored && BodyRequest.contentType(of: lhs) == BodyRequest.contentType(of: rhs)
    }

    static func mime(of message: MessageSnapshot) -> String {
        let type = BodyRequest.contentType(of: message)
        return BodyRequest.mediaType(of: type ?? message.body?.mime ?? message.streamPreview?.mime).mime
    }
}

/// One cancellable query for the currently visible formatted revision. Navigation only changes the cursor.
@MainActor
@Observable
final class JSONFieldSearch {
    struct Name: Equatable, Sendable {
        let value: String
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.value.utf8.elementsEqual(rhs.value.utf8) }
    }

    struct Job: Equatable, Sendable {
        let flow: String
        let presentation: String?
        let revision: UUID
        let name: Name
    }

    struct Selection {
        let index: Int
        let result: JSONFieldMatches

        var shown: Int { result.matches.count }
        var count: Int { result.count }
        var match: JSONFieldMatches.Match? { shown == 0 ? nil : result.matches[index] }
    }

    typealias Finder = @Sendable (String, String, [Int]) async -> JSONFieldMatches?

    private var job: Job?
    private var result: JSONFieldMatches?
    private var index = 0
    private var rejected = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let find: Finder

    init(find: @escaping Finder = { name, text, breaks in
        await offMain { JSONFormatter.find(name, in: text, displayBreaks: breaks) }
    }) {
        self.find = find
    }

    @discardableResult
    func show(_ job: Job?, text: String? = nil, displayBreaks: [Int] = [],
              isCurrent: @escaping () -> Bool = { true }) -> Task<Void, Never>? {
        guard job != self.job || rejected else { return task }
        task?.cancel()
        task = nil
        self.job = job
        result = nil
        index = 0
        rejected = false
        guard let job, let text else { return nil }
        guard isCurrent() else {
            rejected = true
            return nil
        }
        let find = find
        task = Task { [weak self] in
            let matches = await find(job.name.value, text, displayBreaks)
            guard !Task.isCancelled, let self, self.job == job else { return }
            task = nil
            guard let matches, isCurrent() else {
                rejected = true
                return
            }
            result = matches
        }
        return task
    }

    func wasRejected(_ job: Job?) -> Bool { job == self.job && rejected }

    func selection(for job: Job?) -> Selection? {
        guard job == self.job, let result else { return nil }
        return Selection(index: index, result: result)
    }

    func step(_ amount: Int, for job: Job?) {
        guard let selection = selection(for: job), selection.shown > 1 else { return }
        index = (index + amount + selection.shown) % selection.shown
    }
}
