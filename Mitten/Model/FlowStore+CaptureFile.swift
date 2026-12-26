import Foundation

extension FlowStore {
    // A partial query can mean something different. Leave the live search alone and omit it in full.
    var omitsCaptureFilter: Bool { filter.utf8.count > CaptureFile.filterLimit }

    private func snapshot(includingBodies: Bool) -> CaptureFile {
        let retained = order.compactMap { id -> TrafficFlow? in
            guard var flow = flows[id] else { return nil }
            // A saved snapshot cannot receive future capture or replay completions.
            if flow.isPending { flow.interrupted = true }
            flow.webSocket?.end()
            for (_, path) in Self.sides {
                if !includingBodies {
                    flow[keyPath: path].stored = nil
                    flow[keyPath: path].streamPreview = nil
                } else if flow[keyPath: path].streamPreview != nil,
                          flow[keyPath: path].stored == nil,
                          flow[keyPath: path].body == nil || flow[keyPath: path].body?.kind == .unavailable {
                    flow[keyPath: path].stored = StoredBody(bytes: 0, complete: false, reason: .unavailable)
                }
            }
            flow.developmentMock = nil
            flow.rewriteEvidence = nil
            flow.discardLiveSimulation()
            flow.destination = nil
            return flow
        }
        return CaptureFile(version: includingBodies ? CaptureFile.bodyVersion : CaptureFile.previewVersion,
                           target: target, title: target == nil ? captureTitle : nil, flows: retained,
                           selectedID: selectedID.flatMap { flows[$0] == nil ? nil : $0 },
                           filter: omitsCaptureFilter ? "" : filter, scope: scope,
                           evicted: evicted, released: released)
    }

    func snapshot() -> CaptureFile { snapshot(includingBodies: false) }

    func captureSizeEstimate() -> (withBodies: Int, withoutBodies: Int) {
        var file = snapshot(includingBodies: true)
        let withBodies = file.estimatedSize
        file.version = CaptureFile.previewVersion
        return (withBodies, file.estimatedSize)
    }

    /// Freeze the rows and clone their ciphertext before yielding to the next store mutation.
    func captureSnapshot(includingBodies: Bool) throws -> CaptureFile.Snapshot {
        var file = snapshot(includingBodies: includingBodies)
        guard includingBodies else { return .init(capture: file) }

        var groups: [String: (spool: BodySpool, records: [String: StoredBody])] = [:]
        for flow in file.flows {
            guard let spool = bodySpool(for: flow) else { continue }
            for (side, path) in Self.sides {
                guard let body = flow[keyPath: path].stored, body.onDisk else { continue }
                groups[spool.id, default: (spool, [:])].records[BodySpool.bodyName(flowID: flow.id, side: side)] = body
            }
        }
        var readers: [String: BodySpool.ExportSnapshot] = [:]
        for (spool, records) in groups.values {
            let snapshot = try spool.makeExportSnapshot(for: records, includeIncomplete: true)
            for name in records.keys where snapshot.contains(name) { readers[name] = snapshot }
        }
        for index in file.flows.indices {
            let id = file.flows[index].id
            for (side, path) in Self.sides {
                guard var body = file.flows[index][keyPath: path].stored, body.onDisk,
                      readers[BodySpool.bodyName(flowID: id, side: side)] == nil else { continue }
                // The bytes were gone before confirmation. Preserve the preview and known coding.
                body.bytes = 0
                body.complete = false
                body.reason = .unavailable
                file.flows[index][keyPath: path].stored = body
            }
        }
        return .init(capture: file, readers: readers)
    }
}
