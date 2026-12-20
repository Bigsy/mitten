import AppKit
import SwiftUI
import XCTest
@testable import Mitten

/// Contrast, palette and URL styling checks for the flat restyle.
@MainActor
final class ThemeTests: XCTestCase {
    fileprivate enum Mode: CaseIterable { case light, dark, highContrastLight, highContrastDark }

    // MARK: Contrast

    func testMeaningHuesKeepTextContrastOnRowsChromeAndTheirOwnFills() throws {
        for mode in Mode.allCases {
            let minimum = mode.minimumContrast
            for (name, color) in Theme.Palette.meaning {
                let hue = color.value(mode)
                for (surfaceName, surface) in try surfaces(mode) {
                    XCTAssertGreaterThanOrEqual(contrast(hue, surface), minimum, "\(name) text on \(surfaceName), \(mode)")
                    // Status badges, tinted buttons and tags draw the hue on a 14% fill of itself.
                    let fill = blend(hue, over: surface, alpha: 0.14)
                    XCTAssertGreaterThanOrEqual(contrast(hue, fill), minimum, "\(name) badge on \(surfaceName), \(mode)")
                }
            }
        }
    }

    func testTertiaryTextKeepsContrastOnEverySurface() throws {
        for mode in Mode.allCases {
            let minimum = mode.minimumContrast
            for (surfaceName, surface) in try surfaces(mode) {
                XCTAssertGreaterThanOrEqual(contrast(Theme.Palette.tertiary.value(mode), surface), minimum,
                                            "tertiary on \(surfaceName), \(mode)")
            }
        }
    }

    func testLiveInkReadsOnTheLiveTint() throws {
        let live = try colorset("CaptureLive")
        for mode in Mode.allCases {
            let minimum = mode.minimumContrast
            let tint = blend(live.value(mode), over: Theme.Palette.chrome.value(mode), alpha: 0.14)
            XCTAssertGreaterThanOrEqual(contrast(Theme.Palette.liveInk.value(mode), tint), minimum, "live tint, \(mode)")
            // The toolbar's LIVE label has no fill of its own.
            XCTAssertGreaterThanOrEqual(contrast(Theme.Palette.liveInk.value(mode), Theme.Palette.chrome.value(mode)), minimum,
                                        "LIVE label, \(mode)")
        }
        // Amber itself is a fill colour, too light for text in light mode. That's why the Sent from Mitten tag uses liveInk.
        XCTAssertLessThan(contrast(live.light, Theme.Palette.chrome.light), 4.5)
    }

    func testSolidAndPrimaryButtonLabelsKeepContrast() throws {
        let live = try colorset("CaptureLive")
        for mode in Mode.allCases {
            let minimum = mode.minimumContrast
            XCTAssertGreaterThanOrEqual(contrast(Theme.Palette.onAccent.value(mode), live.value(mode)), minimum,
                                        "Start Capture label, \(mode)")
            for (name, color) in [("blue", Theme.Palette.blue), ("purple", Theme.Palette.purple)] {
                XCTAssertGreaterThanOrEqual(contrast(Theme.Palette.onSolid.value(mode), color.value(mode)), minimum,
                                            "label on solid \(name), \(mode)")
            }
        }
    }

    /// An unfocused sidebar selection sits on the list's grey plate, the system's unemphasized selection colour. Its
    /// title, count and a duplicate app's key line are ink there; the selection mark and secondary fall below 4.5:1 on
    /// the dark plate. AppKit resolves high-contrast system colours only while Increase Contrast is on, so this checks
    /// light and dark.
    func testSidebarSelectionTextKeepsContrast() throws {
        let ink = try colorset("InspectorInk")
        for (mode, appearance) in [(Mode.light, NSAppearance.Name.aqua), (.dark, .darkAqua)] {
            let plate = resolved(.unemphasizedSelectedContentBackgroundColor, appearance)
            XCTAssertGreaterThanOrEqual(contrast(ink.value(mode), plate), 4.5, "ink on the sidebar selection, \(mode)")
        }
    }

    func testSelectionMarkAndFailureColoursKeepContrast() throws {
        let failure = try colorset("TrafficFailure")
        for mode in Mode.allCases {
            let minimum = mode.minimumContrast
            XCTAssertGreaterThanOrEqual(contrast(failure.value(mode), Theme.Palette.chrome.value(mode)), minimum,
                                        "URL incomplete, \(mode)")
        }
    }

    // MARK: Increase Contrast

    func testThemeColorsPickTheirHighContrastPairForIncreaseContrastAppearances() {
        let color = ThemeColor(light: 0x111111, dark: 0x222222, highContrastLight: 0x333333, highContrastDark: 0x444444)
        XCTAssertEqual(color.hex(matching: .aqua), 0x111111)
        XCTAssertEqual(color.hex(matching: .darkAqua), 0x222222)
        XCTAssertEqual(color.hex(matching: .accessibilityHighContrastAqua), 0x333333)
        XCTAssertEqual(color.hex(matching: .accessibilityHighContrastDarkAqua), 0x444444)
        XCTAssertEqual(color.hex(matching: nil), 0x111111)
        XCTAssertEqual(ThemeColor.appearances, [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua])
        // AppKit only hands out high-contrast appearances while Increase Contrast is on, so resolve the normal pair here.
        XCTAssertEqual(resolved(color.nsColor, .aqua), 0x111111)
        XCTAssertEqual(resolved(color.nsColor, .darkAqua), 0x222222)
    }

    func testEveryMeaningHueHasItsOwnHighContrastValues() {
        for (name, color) in Theme.Palette.meaning + [("tertiary", Theme.Palette.tertiary)] {
            XCTAssertNotEqual(color.highContrastLight, color.light, name)
            XCTAssertNotEqual(color.highContrastDark, color.dark, name)
        }
    }

    // MARK: URL styling

    func testURLStyleKeepsEveryCharacterInOrder() {
        let cases: [(String?, String, String)] = [
            ("https", "api.parcel.test", "/v1/projects/42/activity?cursor=eyJwYWdlIjoyfQ%3D%3D&x#top"),
            ("http", "localhost:8787", "/v1/orders"),
            ("http", "[::1]:8080", "/health?a=&=b&&c"),
            (nil, "host:", ""),
            (nil, "", "?only=query"),
        ]
        for (scheme, host, path) in cases {
            let styled = URLStyle.attributed(scheme: scheme, host: host, path: path)
            XCTAssertEqual(String(styled.characters), (scheme.map { $0 + "://" } ?? "") + host + path)
        }
        let full = "https://api.parcel.test:8443/v1/shipments/3b456/labels?limit=25#page"
        XCTAssertEqual(String(URLStyle.attributed(url: full).characters), full)
    }

    func testURLStyleStylesOnlyTheStartOfALongURL() {
        let query = (0..<20_000).map { "key\($0)=value\($0)" }.joined(separator: "&")
        let path = "/v1/search?" + query
        let styled = URLStyle.attributed(host: "api.parcel.test", path: path)
        XCTAssertEqual(String(styled.characters), "api.parcel.test" + path)
        // Each query pair costs three runs, so 20,000 pairs would be 60,000 runs without the limit.
        XCTAssertLessThan(styled.runs.count, URLStyle.styledLimit / 2)

        let longHost = String(repeating: "a", count: URLStyle.styledLimit + 10)
        let hostOnly = URLStyle.attributed(host: longHost, path: "/tail")
        XCTAssertEqual(String(hostOnly.characters), longHost + "/tail")
        XCTAssertLessThanOrEqual(hostOnly.runs.count, 2)
    }

    func testLoopbackHostsAreRecognisedInEverySpelling() {
        for host in ["localhost", "LOCALHOST.", "api.localhost", "127.0.0.1", "127.1.2.3", "[::1]", "::1",
                     "[0:0:0:0:0:0:0:1]", "[::ffff:127.0.0.1]"] {
            XCTAssertTrue(Theme.isLoopback(host), host)
        }
        for host in ["127.example.com", "localhost.example.com", "10.0.0.1", "[::2]", "[fe80::1]", "api.parcel.test", ""] {
            XCTAssertFalse(Theme.isLoopback(host), host)
        }
    }

    // MARK: Durations and hosts

    func testSlowTiersFollowTheDisplayedMilliseconds() {
        func shown(_ value: Double) -> String { "\(value.formatted(.number.precision(.fractionLength(0)))) ms" }
        XCTAssertEqual(Theme.duration(milliseconds: 999.4), Theme.secondary)
        XCTAssertEqual(Theme.duration(milliseconds: 999.5), Theme.orange, "rounds to an even 1,000")
        XCTAssertEqual(Theme.duration(milliseconds: 999.6), Theme.orange)
        XCTAssertEqual(Theme.duration(milliseconds: 1_000), Theme.orange)
        XCTAssertEqual(Theme.duration(milliseconds: 2_999.4), Theme.orange)
        XCTAssertEqual(Theme.duration(milliseconds: 2_999.5), Theme.red, "rounds to an even 3,000")
        XCTAssertEqual(Theme.duration(milliseconds: 2_999.6), Theme.red)
        XCTAssertEqual(Theme.duration(milliseconds: nil), Theme.tertiary)
        // The colour and the text must agree in any locale's grouping.
        for (ended, value) in [(0.9996, 1_000.0), (0.9995, 1_000.0), (2.9996, 3_000.0), (0.9994, 999.0)] {
            XCTAssertEqual(TrafficFlow(id: "slow", started: 0, ended: ended).duration, shown(value))
        }
    }

    func testRowsAndInspectorColourHostsByTheSidebarsDomainKey() {
        for url in ["http://localhost.:8787/v1", "http://user:pw@API.Parcel.test/x", "https://api.parcel.test:8443/",
                    "http://[0:0:0:0:0:0:0:1]:8787/v1", "http://[::1]/health", "http://127.0.0.1:8787/"] {
            let flow = TrafficFlow(id: url, method: "GET", url: url)
            let key = TrafficScope.domain(url)?.key
            XCTAssertNotNil(key, url)
            XCTAssertEqual(Theme.hostKey(flow.urlParts.host), key.map(Theme.hostKey), url)
            XCTAssertEqual(Theme.hue(for: flow.urlParts.host), Theme.hue(for: key ?? ""), url)
        }
        XCTAssertEqual(Theme.hostKey("user:pw@LocalHost.:8787"), "localhost")
        XCTAssertEqual(Theme.hostKey("[FE80::1]:443"), "fe80::1")
        XCTAssertEqual(Theme.hostKey("::1"), "::1")
        XCTAssertEqual(Theme.hue(for: "localhost.:8787"), Theme.teal)
        XCTAssertEqual(Theme.hue(for: "[0:0:0:0:0:0:0:1]:8787"), Theme.teal)
        // URLComponents decodes %00, and inet_pton would stop at the NUL and see 127.0.0.1.
        let malformed = TrafficScope.domain("http://127.0.0.1%00.example/")?.key ?? "127.0.0.1\u{0}.example"
        XCTAssertFalse(Theme.isLoopback(malformed))
        XCTAssertFalse(Theme.isLoopback("127.0.0.1\u{0}.example"))
        XCTAssertFalse(Theme.isLoopback("[::1\u{0}]"))
    }

    func testRowInputStaysBoundedForLongAuthoritiesAndCombiningMarks() {
        let userInfo = String(repeating: "u", count: 400_000) + "@localhost:8787"
        let longHost = URLStyle.rowInput(host: userInfo, path: "/v1/orders"[...])
        XCTAssertLessThanOrEqual(longHost.host.unicodeScalars.count + longHost.path.unicodeScalars.count, URLStyle.rowLimit)
        let marks = "/" + "e" + String(repeating: "\u{0301}", count: 200_000)
        XCTAssertLessThan(marks.count, URLStyle.rowLimit, "a character cap alone would keep all of it")
        let combining = URLStyle.rowInput(host: "api.parcel.test", path: marks[...])
        XCTAssertLessThanOrEqual(combining.host.unicodeScalars.count + combining.path.unicodeScalars.count, URLStyle.rowLimit)
        XCTAssertEqual(URLStyle.rowInput(host: "api.parcel.test", path: "/v1/projects?x=1"[...]).path, "/v1/projects?x=1")
        let start = Date()
        for input in [longHost, combining] {
            let styled = URLStyle.row(host: input.host, path: input.path, hueKey: "localhost")
            XCTAssertEqual(styled.string, input.host + input.path)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)

        // The inspector styles the start by scalars too, and the row's VoiceOver summary is bounded the same way.
        let cluster = "http://api.parcel.test/" + "e" + String(repeating: "\u{0301}", count: 200_000)
        let inspectorStart = Date()
        XCTAssertEqual(String(URLStyle.attributed(url: cluster).characters), cluster)
        XCTAssertLessThan(Date().timeIntervalSince(inspectorStart), 0.25)
        let row = TrafficRow(TrafficFlow(id: "cluster", method: "GET", url: cluster), target: nil)
        XCTAssertLessThan(row.accessibilityName.unicodeScalars.count, 600)
        // An unparseable 400 KB authority reads only its first 1,024 scalars for its colour, so a 4 MB one costs
        // the same as a 40 KB one.
        let large = String(repeating: "\u{00FC}", count: 4_000_000), small = String(repeating: "\u{00FC}", count: 40_000)
        XCTAssertEqual(Theme.hostHueIndex(for: large), Theme.hostHueIndex(for: small))
        func time(_ host: String) -> TimeInterval {
            let start = Date()
            for _ in 0..<20 { _ = Theme.hostHueIndex(for: host) }
            return Date().timeIntervalSince(start)
        }
        _ = time(small)
        XCTAssertLessThan(time(large), max(0.05, time(small) * 5))
    }

    /// Dense query strings make about one run per character. The store keeps hard limits on rows and runs.
    /// "café" with é and with e plus a combining accent are equal Swift Strings, but a row must keep its own bytes.
    func testRowCacheKeepsCanonicallyEquivalentURLsApart() {
        let composed = "/caf\u{00E9}", decomposed = "/cafe\u{0301}"
        XCTAssertEqual(composed, decomposed)
        let first = URLStyle.row(host: "api.parcel.test", path: composed, hueKey: "api.parcel.test")
        let second = URLStyle.row(host: "api.parcel.test", path: decomposed, hueKey: "api.parcel.test")
        XCTAssertEqual(Array(first.string.utf8), Array(("api.parcel.test" + composed).utf8))
        XCTAssertEqual(Array(second.string.utf8), Array(("api.parcel.test" + decomposed).utf8))
    }

    func testRowCacheKeepsHardLimitsOnRowsAndRuns() {
        let cache = URLStyle.RowCache(entryLimit: 512, runLimit: 16_384)
        let dense = URLStyle.rowText(host: "api.parcel.test", path: "/search?" + String(repeating: "x=y&", count: 250), hue: 0)
        let light = URLStyle.rowText(host: "api.parcel.test", path: "/v1/projects", hue: 0)
        XCTAssertGreaterThan(dense.runs, 900)
        func key(_ index: Int) -> URLStyle.RowKey { URLStyle.RowKey(hue: 0, host: "api.parcel.test", path: "/\(index)") }
        for index in 0..<1_200 {
            let styled = index.isMultiple(of: 3) ? dense : light
            cache.insert(styled.value, runs: styled.runs, for: key(index))
            XCTAssertLessThanOrEqual(cache.count, 512)
            XCTAssertLessThanOrEqual(cache.runs, 16_384)
        }
        XCTAssertGreaterThan(cache.count, 0)
        XCTAssertNotNil(cache.value(for: key(1_199)), "the newest row stays")
        XCTAssertNil(cache.value(for: key(0)), "the oldest row went first")
        XCTAssertLessThanOrEqual(URLStyle.rowCache.runs, URLStyle.rowCache.runLimit)
    }

    // MARK: Selection and pressed states

    /// selectedContentBackgroundColor and controlAccentColor for sampled system accents,
    /// light then dark, read with -AppleAccentColor: red, orange, yellow, green, blue, purple, pink.
    private let tableFills: [UInt32] = [0xC4262B, 0xD13539, 0xD96B0A, 0xC96003, 0xE1AC15, 0xD19E00, 0x4DA033, 0x43932A,
                                        0x0064E1, 0x0059D1, 0x7D2A7E, 0x803482, 0xD93B86, 0xC93379]
    private let controlAccents: [UInt32] = [0xE0383E, 0xFF5257, 0xF7821B, 0xF7821B, 0xFFC726, 0xFFC600, 0x62BA46, 0x62BA46,
                                            0x007AFF, 0x007AFF, 0x953D96, 0xA550A7, 0xF74F9E, 0xF74F9E]

    func testTextOnTheFocusedTableSelectionReadsOnEveryAccent() {
        for fill in tableFills {
            let ink = Theme.selectionInk(on: fill)
            XCTAssertGreaterThanOrEqual(contrast(ink, fill), 4.5, String(format: "ink on %06X", fill))
            let badge = ink == 0xFFFFFF ? blend(0x000000, over: fill, alpha: 0.15) : blend(0xFFFFFF, over: fill, alpha: 0.3)
            XCTAssertGreaterThanOrEqual(contrast(ink, badge), 4.5, String(format: "badge on %06X", fill))
        }
        XCTAssertEqual(Theme.selectionInk(on: 0x0064E1), 0xFFFFFF)
        XCTAssertEqual(Theme.selectionInk(on: 0xE1AC15), 0x000000, "yellow")
        XCTAssertEqual(Theme.selectionInk(on: 0xD93B86), 0x000000, "pink, where white is 4.27:1")
        // White or black: one of them reaches sqrt(21), about 4.58:1, on any colour.
        for r in stride(from: 0, through: 255, by: 17) {
            for g in stride(from: 0, through: 255, by: 17) {
                for b in stride(from: 0, through: 255, by: 17) {
                    let fill = UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b)
                    XCTAssertGreaterThanOrEqual(contrast(Theme.selectionInk(on: fill), fill), 4.58, String(format: "%06X", fill))
                }
            }
        }
    }

    func testTextOnTheFocusedSidebarSelectionContrastsWithSampledFills() {
        for (accent, fill) in zip(controlAccents, tableFills) {
            let increased = Theme.sidebarSelectionInk(accent: accent, fill: fill, increasedContrast: true)
            XCTAssertGreaterThanOrEqual(contrast(increased, fill), 4.5, String(format: "%06X with Increase Contrast", fill))
            guard accent != Theme.defaultSidebarAccent else { continue }
            let standard = Theme.sidebarSelectionInk(accent: accent, fill: fill, increasedContrast: false)
            XCTAssertGreaterThanOrEqual(contrast(standard, fill), 4.5, String(format: "%06X", fill))
        }
    }

    func testSidebarUsesThePaintedFillWhenItsInkDiffersFromTheAccent() {
        let reds: [(UInt32, UInt32)] = [(0xE0383E, 0xC4262B), (0xFF5257, 0xD13539)]
        for (accent, fill) in reds {
            XCTAssertEqual(Theme.selectionInk(on: accent), 0x000000)
            XCTAssertLessThan(contrast(0x000000, fill), 4.5)
            let ink = Theme.sidebarSelectionInk(accent: accent, fill: fill, increasedContrast: false)
            XCTAssertEqual(ink, 0xFFFFFF)
            XCTAssertGreaterThanOrEqual(contrast(ink, fill), 4.5)
        }
    }

    /// A focused sidebar in an inactive window sits on AppKit's grey selection, not the accent, so it must not
    /// take accent ink (black on the dark grey was 1.32:1).
    func testSidebarTakesAccentInkOnlyInAnActiveWindow() {
        XCTAssertTrue(SidebarRow.onAccent(selected: true, focused: true, windowActive: true))
        XCTAssertFalse(SidebarRow.onAccent(selected: true, focused: true, windowActive: false))
        XCTAssertFalse(SidebarRow.onAccent(selected: true, focused: false, windowActive: true))
        XCTAssertFalse(SidebarRow.onAccent(selected: false, focused: true, windowActive: true))
    }

    /// Test the exception with the accent itself as a synthetic fill where the two modes select different inks.
    func testDefaultBlueSidebarExceptionIsPinned() {
        XCTAssertEqual(Theme.defaultSidebarAccent, 0x007AFF)
        XCTAssertEqual(Theme.sidebarSelectionInk(accent: 0x007AFF, fill: 0x007AFF, increasedContrast: false), 0xFFFFFF)
        XCTAssertEqual(contrast(0xFFFFFF, 0x007AFF), 4.02, accuracy: 0.01)
        XCTAssertEqual(Theme.sidebarSelectionInk(accent: 0x007AFF, fill: 0x007AFF, increasedContrast: true), 0x000000,
                       "Increase Contrast has no exception")
        XCTAssertGreaterThanOrEqual(contrast(0x000000, 0x007AFF), 4.5)
    }

    func testDefaultBlueSidebarPairsFromMacOS26() {
        let accent: UInt32 = 0x007AFF
        let standardFills: [UInt32] = [0x0064E1, 0x0059D1]
        for fill in standardFills {
            let ink = Theme.sidebarSelectionInk(accent: accent, fill: fill, increasedContrast: false)
            XCTAssertEqual(ink, 0xFFFFFF)
            XCTAssertGreaterThanOrEqual(contrast(ink, fill), 4.5)
        }
        let increasedFill: UInt32 = 0x0040DD
        let ink = Theme.sidebarSelectionInk(accent: increasedFill, fill: increasedFill, increasedContrast: true)
        XCTAssertEqual(ink, 0xFFFFFF)
        XCTAssertGreaterThanOrEqual(contrast(ink, increasedFill), 4.5)
    }

    /// Hover and press change fills, never the label's opacity. Increase Contrast keeps resting fills.
    func testHoveredAndPressedControlsKeepTheirLabelsReadable() throws {
        let live = try colorset("CaptureLive"), ink = try colorset("InspectorInk"), secondary = try colorset("InspectorSecondary")
        for mode in [Mode.light, .dark] {
            let chrome = Theme.Palette.chrome.value(mode)
            XCTAssertGreaterThanOrEqual(contrast(ink.value(mode), Theme.Palette.controlHover.value(mode)), 4.5, "neutral, \(mode)")
            XCTAssertGreaterThanOrEqual(contrast(secondary.value(mode), Theme.Palette.controlFill.value(mode)), 4.5, "quiet, \(mode)")
            XCTAssertGreaterThanOrEqual(contrast(secondary.value(mode), Theme.Palette.controlHover.value(mode)), 4.5, "pressed tab, \(mode)")
            XCTAssertGreaterThanOrEqual(contrast(Theme.Palette.onAccent.value(mode), blend(live.value(mode), over: chrome, alpha: 0.88)), 4.5,
                                        "Start Capture, \(mode)")
            for (name, color) in [("blue", Theme.Palette.blue), ("purple", Theme.Palette.purple)] {
                XCTAssertGreaterThanOrEqual(contrast(Theme.Palette.onSolid.value(mode), blend(color.value(mode), over: chrome, alpha: 0.88)), 4.5,
                                            "solid \(name), \(mode)")
            }
        }
        for mode in [Mode.highContrastLight, .highContrastDark] {
            XCTAssertGreaterThanOrEqual(contrast(ink.value(mode), Theme.Palette.controlFill.value(mode)), 7, "neutral, \(mode)")
            XCTAssertGreaterThanOrEqual(contrast(secondary.value(mode), Theme.Palette.controlFill.value(mode)), 7, "tab, \(mode)")
        }
    }

    func testRowURLRunsAreCachedAndMatchTheUncachedRuns() {
        let first = URLStyle.row(host: "api.parcel.test", path: "/v1/projects/42?x=1", hueKey: "api.parcel.test")
        let second = URLStyle.row(host: "api.parcel.test", path: "/v1/projects/42?x=1", hueKey: "api.parcel.test")
        XCTAssertTrue(first === second, "the second request reuses the cached runs")
        let hue = Theme.hostHueIndex(for: "api.parcel.test")
        XCTAssertEqual(first, URLStyle.rowText(host: "api.parcel.test", path: "/v1/projects/42?x=1", hue: hue).value)
        // The drawn runs carry the same text and host colour as the SwiftUI ones the inspector shows.
        let inspector = URLStyle.attributed(host: "api.parcel.test", path: "/v1/projects/42?x=1", hueKey: "api.parcel.test")
        XCTAssertEqual(first.string, String(inspector.characters))
        XCTAssertEqual(first.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, Theme.hostHueName(index: hue).native)
    }

    // MARK: Status

    func testStatusBadgeSpeaksOneLabel() {
        XCTAssertEqual(StatusBadge.accessibilityLabel(text: "…", pending: true, mocked: false), "Pending")
        XCTAssertEqual(StatusBadge.accessibilityLabel(text: "422", pending: false, mocked: true), "422, mocked")
        XCTAssertEqual(StatusBadge.accessibilityLabel(text: "Interrupted", pending: false, mocked: false), "Interrupted")
    }

    func testCountSummaryShowsFilteredCounts() {
        let store = FlowStore()
        PreviewFixture.seed(store)
        XCTAssertEqual(store.countSummary, "40 requests")
        store.setFilter("status:5xx")
        XCTAssertEqual(store.countSummary, "\(store.visibleRows.count) of 40 shown")
        XCTAssertLessThan(store.visibleRows.count, 40)
    }

    func testInterruptedExchangeReadsAsAnErrorInTheTableAndInspector() {
        var flow = TrafficFlow(id: "cut", method: "GET", url: "https://api.parcel.test/v1/session")
        flow.interrupted = true
        XCTAssertTrue(flow.isErrored)
        XCTAssertTrue(TrafficRow(flow, target: nil).errored)
        flow.status = 200
        XCTAssertFalse(flow.isErrored, "a response arrived before the interruption")
        flow.error = "Connection reset"
        XCTAssertTrue(flow.isErrored)
    }

    // MARK: Helpers

    private func surfaces(_ mode: Mode) throws -> [(String, UInt32)] {
        let rows = alternatingRows(dark: mode.isDark)
        return [("row", rows.0), ("alternate row", rows.1), ("chrome", Theme.Palette.chrome.value(mode)),
                ("canvas", try colorset("TrafficCanvas").value(mode)), ("inspector", try colorset("InspectorSurface").value(mode))]
    }

    /// The inset table draws rows in AppKit's alternating content colours, the second over the first.
    private func alternatingRows(dark: Bool) -> (UInt32, UInt32) {
        var result: (UInt32, UInt32) = (0, 0)
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            let colors = NSColor.alternatingContentBackgroundColors.map { $0.usingColorSpace(.sRGB)! }
            let base = hex(colors[0])
            result = (base, blend(hex(colors[1]), over: base, alpha: Double(colors[1].alphaComponent)))
        }
        return result
    }

    /// Reads a colorset from the source tree, because AppKit won't resolve its high-contrast variants
    /// unless Increase Contrast is on for the whole Mac.
    private func colorset(_ name: String) throws -> ThemeColor {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Mitten/Assets.xcassets/\(name).colorset/Contents.json")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var values: [String: UInt32] = [:]
        for entry in try XCTUnwrap(json["colors"] as? [[String: Any]]) {
            let appearances = (entry["appearances"] as? [[String: String]] ?? []).map { "\($0["appearance"]!)=\($0["value"]!)" }
            let components = try XCTUnwrap((entry["color"] as? [String: Any])?["components"] as? [String: String])
            let channel = { (key: String) -> UInt32 in UInt32((Double(components[key]!)! * 255).rounded()) }
            let key = appearances.sorted().joined(separator: ",")
            values[key] = channel("red") << 16 | channel("green") << 8 | channel("blue")
        }
        return ThemeColor(light: try XCTUnwrap(values[""]), dark: try XCTUnwrap(values["luminosity=dark"]),
                        highContrastLight: try XCTUnwrap(values["contrast=high"]),
                        highContrastDark: try XCTUnwrap(values["contrast=high,luminosity=dark"]))
    }

    private func resolved(_ color: NSColor, _ name: NSAppearance.Name) -> UInt32 {
        var value: UInt32 = 0
        NSAppearance(named: name)!.performAsCurrentDrawingAppearance { value = hex(color) }
        return value
    }

    private func hex(_ color: NSColor) -> UInt32 {
        let c = color.usingColorSpace(.sRGB)!
        let channel = { (v: CGFloat) in UInt32((v * 255).rounded()) }
        return channel(c.redComponent) << 16 | channel(c.greenComponent) << 8 | channel(c.blueComponent)
    }

    private func blend(_ top: UInt32, over bottom: UInt32, alpha: Double) -> UInt32 {
        func mix(_ shift: UInt32) -> UInt32 {
            let a = Double((top >> shift) & 0xFF), b = Double((bottom >> shift) & 0xFF)
            return UInt32((a * alpha + b * (1 - alpha)).rounded())
        }
        return mix(16) << 16 | mix(8) << 8 | mix(0)
    }

    /// WCAG 2 contrast ratio.
    private func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        func luminance(_ hex: UInt32) -> Double {
            let linear = [16, 8, 0].map { shift -> Double in
                let v = Double((hex >> UInt32(shift)) & 0xFF) / 255
                return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }
}

private extension ThemeTests.Mode {
    var isDark: Bool { self == .dark || self == .highContrastDark }
    var isHighContrast: Bool { self == .highContrastLight || self == .highContrastDark }
    /// WCAG AA for text, or AAA when Increase Contrast is on.
    var minimumContrast: Double { isHighContrast ? 7.0 : 4.5 }
}

private extension ThemeColor {
    func value(_ mode: ThemeTests.Mode) -> UInt32 {
        switch mode {
        case .light: light
        case .dark: dark
        case .highContrastLight: highContrastLight
        case .highContrastDark: highContrastDark
        }
    }
}
