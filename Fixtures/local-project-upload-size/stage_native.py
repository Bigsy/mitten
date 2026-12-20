#!/usr/bin/env python3
"""Instrument a disposable source tree's existing Debug acceptance driver."""

import argparse
from pathlib import Path


HEARTBEAT = """
        let heartbeatURL = directory.appending(path: "app-heartbeat.tsv")
        FileManager.default.createFile(atPath: heartbeatURL.path, contents: nil)
        let heartbeatFile = try FileHandle(forWritingTo: heartbeatURL)
        let heartbeat = Task { @MainActor in
            let interval = 0.020
            var previousTick = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(20))
                let tick = ProcessInfo.processInfo.systemUptime
                let delay = max(0, tick - previousTick - interval) * 1_000
                try heartbeatFile.write(contentsOf: Data("\\(tick)\\t\\(delay)\\t\\(capture.phase)\\n".utf8))
                previousTick = tick
            }
        }
        defer {
            heartbeat.cancel()
            try? heartbeatFile.close()
        }
        var heldWindow: NSWindow?
        defer { heldWindow?.close() }
"""

SELECTION = """
                case "hold-inspector":
                    guard let row = capture.store.visibleRows.last else {
                        throw CertificateIssue("The fixture needs a row to select.")
                    }
                    capture.store.selectedID = row.id
                    guard let flow = capture.store.selected else {
                        throw CertificateIssue("The fixture row did not select.")
                    }
                    let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 1040, height: 640),
                                          styleMask: [.titled, .resizable], backing: .buffered, defer: false)
                    window.isReleasedWhenClosed = false
                    showInspector(flow, store: capture.store, in: window).layoutSubtreeIfNeeded()
                    heldWindow = window
                    try write(["id": row.id], "inspector-held.json", in: directory)
"""

DRIVER = Path("Mitten/App/OrbStackAcceptance.swift")


def instrument(source):
    """The driver's source with the heartbeat and the held inspector; ValueError if an anchor moved."""
    for hit, replacement in (
        ("        launch.windowAppeared(capture)\n", HEARTBEAT + "        launch.windowAppeared(capture)\n"),
        ('                case "stop": capture.stop()\n', SELECTION + '                case "stop": capture.stop()\n'),
    ):
        if source.count(hit) != 1:
            raise ValueError("Debug acceptance driver changed")
        source = source.replace(hit, replacement)
    return source


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source_tree", type=Path)
    args = parser.parse_args()
    root = args.source_tree.resolve(strict=True)
    if not root.is_relative_to(Path("/private/tmp")):
        parser.error("use a disposable source tree under /private/tmp")
    path = root / DRIVER
    try:
        path.write_text(instrument(path.read_text()))
    except ValueError as error:
        parser.error(str(error))
