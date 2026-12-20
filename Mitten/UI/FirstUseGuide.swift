import SwiftUI

/// Mitten's kitten in the first-use guides. The picture stays still.
struct GuideKitten: View {
    var size: CGFloat
    var badge: String?
    var badgeColor: Color = .orange
    var celebrating = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Image("ParcelKitten").resizable().scaledToFit()
                .frame(width: size, height: size)
            if let badge {
                Image(systemName: badge)
                    .font(.system(size: max(12, size * 0.22), weight: .semibold))
                    .foregroundStyle(badgeColor)
                    .contentTransition(.symbolEffect(.replace))
                    .symbolEffect(.bounce, value: celebrating)
                    .padding(max(3, size * 0.05))
                    .background(Theme.chrome, in: Circle())
            }
        }
        .overlay { if celebrating && !reduceMotion { GuideSparkles(size: size) } }
        .accessibilityHidden(true)
    }
}

/// A single burst of sparkles and paw prints around the kitten when a guide finishes.
private struct GuideSparkles: View {
    let size: CGFloat
    @State private var burst = false
    private static let marks: [(symbol: String, degrees: Double, reach: CGFloat)] = [
        ("sparkle", -150, 0.62), ("pawprint.fill", -100, 0.72), ("sparkle", -45, 0.68),
        ("sparkle", 20, 0.7), ("pawprint.fill", 165, 0.6),
    ]

    var body: some View {
        ZStack {
            ForEach(Self.marks.indices, id: \.self) { index in
                let mark = Self.marks[index]
                let angle = mark.degrees * .pi / 180
                Image(systemName: mark.symbol)
                    .font(.system(size: size * 0.17, weight: .bold))
                    .foregroundStyle(index.isMultiple(of: 2) ? Color.orange : Theme.liveInk)
                    .offset(x: burst ? cos(angle) * size * mark.reach : 0, y: burst ? sin(angle) * size * mark.reach : 0)
                    .scaleEffect(burst ? 1 : 0.3)
                    .animation(.spring(duration: 0.6, bounce: 0.4), value: burst)
                    .opacity(burst ? 0 : 1)
                    .animation(.easeIn(duration: 0.5).delay(0.8), value: burst)
            }
        }
        .allowsHitTesting(false)
        .onAppear { burst = true }
    }
}

/// A guide's progress: paw prints for finished steps and a filled dot for the current one.
struct GuideSteps: View {
    let titles: [String]
    /// The current step, or titles.count once every step is done.
    let current: Int
    var skipped: Int?

    var body: some View {
        HStack(spacing: 3) {
            ForEach(titles.indices, id: \.self) { index in
                if index > 0 {
                    Capsule().fill(index <= current ? Theme.liveInk.opacity(0.5) : Theme.divider)
                        .frame(width: 8, height: 1.5)
                }
                step(index)
            }
        }
        .animation(.spring(duration: 0.35), value: current)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private func step(_ index: Int) -> some View {
        let skippedStep = index == skipped
        let done = index < current && !skippedStep
        let now = index == current
        let symbol = skippedStep ? "forward.fill" : done ? "pawprint.fill" : now ? "circle.fill" : "circle"
        return HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: now ? 7 : 9, weight: .bold))
            Text(titles[index]).lineLimit(1).fixedSize()
        }
        .font(.system(size: 11, weight: now ? .semibold : .medium))
        .foregroundStyle(done || skippedStep ? Theme.liveInk : now ? Theme.ink : Theme.secondary)
        .padding(.horizontal, 7)
        .frame(height: 20)
        .background(now ? Theme.live.opacity(0.2) : Color.clear, in: Capsule())
    }

    private var accessibilityText: String {
        current >= titles.count ? "All \(titles.count) steps done" : "Step \(current + 1) of \(titles.count): \(titles[current])"
    }
}

/// The banner a guide shows above the traffic: the kitten, the steps, what to do next and the guide's actions.
struct GuideCard<Actions: View>: View {
    let steps: [String]
    let current: Int
    var skipped: Int?
    let title: String
    let message: String
    var badge: String?
    var celebrating = false
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HStack(spacing: 14) {
            GuideKitten(size: 62, badge: celebrating ? "checkmark.seal.fill" : badge,
                        badgeColor: celebrating ? Theme.green : .orange, celebrating: celebrating)
            VStack(alignment: .leading, spacing: 4) {
                GuideSteps(titles: steps, current: current, skipped: skipped).padding(.bottom, 2)
                Text(title).font(.title3.bold()).accessibilityAddTraits(.isHeader)
                Text(message).font(.callout).foregroundStyle(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 6) { actions() }.fixedSize()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(LinearGradient(colors: [Color.orange.opacity(celebrating ? 0.22 : 0.15), Theme.chrome],
                                   startPoint: .leading, endPoint: .trailing))
        .hairline()
        .animation(.easeOut(duration: 0.2), value: title)
    }
}

/// The first-use welcome: what Mitten does, the three steps of the tour, and how to begin.
struct WelcomeView: View {
    let canCapture: Bool
    let canInstallDeveloperTools: Bool
    let trySample: () -> Void
    let captureTraffic: () -> Void
    let skip: () -> Void
    let installDeveloperTools: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false

    private static let steps: [(symbol: String, title: String, detail: String)] = [
        ("shippingbox.fill", "Solve a sample case",
         "Find out why a parcel order bounced. About two minutes, offline and with no setup."),
        ("dot.radiowaves.left.and.right", "Catch live traffic",
         "Allow Mitten’s network extension once, then watch your apps’ requests arrive."),
        ("lock.open.fill", "Peek inside HTTPS",
         "Trust Mitten’s certificate and choose your app to read its encrypted requests."),
    ]

    var body: some View {
        // A short window (the minimum is 440 pt) gets a smaller kitten and tighter spacing so everything still fits.
        GeometryReader { geometry in
            content(short: geometry.size.height < 580)
                .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .onAppear { shown = true }
    }

    private func content(short: Bool) -> some View {
        let kitten: CGFloat = short ? 60 : 120
        let gap: CGFloat = short ? 12 : 24
        return VStack(spacing: 0) {
            GuideKitten(size: kitten)
                // A soft, still glow in Mitten's amber gives the welcome warmth without movement.
                .background {
                    RadialGradient(colors: [Theme.live.opacity(0.24), Theme.live.opacity(0)], center: .center,
                                   startRadius: kitten * 0.15, endRadius: kitten * 1.45)
                        .frame(width: kitten * 2.9, height: kitten * 2.9)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .overlay(alignment: .topLeading) { greeting.offset(x: kitten - 4, y: short ? 0 : 4) }
                .padding(.bottom, short ? 8 : 14)
            Text("Welcome to Mitten")
                .font(.system(size: 26, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            Text("See the web requests your Mac apps make: what they sent, what came back, and what happens when you try again.")
                .font(.system(size: 13.5))
                .foregroundStyle(Theme.secondary)
                .frame(maxWidth: 480)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
            HStack(alignment: .top, spacing: 12) {
                ForEach(Self.steps.indices, id: \.self) { index in
                    card(index, padding: short ? 12 : 14)
                        .opacity(shown ? 1 : 0)
                        .offset(y: shown ? 0 : 10)
                        .animation(reduceMotion ? nil : .spring(duration: 0.5).delay(0.15 + Double(index) * 0.08),
                                   value: shown)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 720)
            .padding(.top, gap)
            HStack(spacing: 9) {
                Button(action: trySample) { Label("Start with the sample", systemImage: "shippingbox.fill") }
                    .buttonStyle(FlatButtonStyle(kind: .primary, height: 34))
                    .modifier(ButtonKeyboardFocus(action: trySample))
                    .keyboardShortcut(.defaultAction)
                Button("Capture my traffic", action: captureTraffic)
                    .buttonStyle(FlatButtonStyle(height: 34))
                    .modifier(ButtonKeyboardFocus(action: captureTraffic))
                    .disabled(!canCapture)
                Button("Skip for now", action: skip)
                    .buttonStyle(FlatButtonStyle(kind: .quiet, height: 34))
                    .modifier(ButtonKeyboardFocus(action: skip))
                    .keyboardShortcut(.cancelAction)
            }
            .font(Theme.control)
            .padding(.top, gap)
            developerTools
                .padding(.top, short ? 8 : 14)
            Label("Your traffic stays on this Mac. Both guides are in the Help menu.", systemImage: "lock.shield")
                .font(.caption)
                .foregroundStyle(Theme.secondary)
                .padding(.top, short ? 8 : 14)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 24)
        .padding(.vertical, short ? 12 : 24)
    }

    private var developerTools: some View {
        HStack(spacing: 10) {
            Image(systemName: "terminal")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Theme.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Command line tool and agent skill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                Text("Optional. Install later from the Mitten menu.")
                    .font(.caption)
                    .foregroundStyle(Theme.secondary)
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Install Both…", action: installDeveloperTools)
                .buttonStyle(FlatButtonStyle(height: 26))
                .modifier(ButtonKeyboardFocus(action: installDeveloperTools))
                .disabled(!canInstallDeveloperTools)
                .accessibilityHint("Review installation of the command line tool and agent skill.")
                .accessibilityIdentifier("welcome-install-developer-tools")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Theme.chrome, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .frame(maxWidth: 480)
    }

    private var greeting: some View {
        Text("Hi! I’m Mitten.")
            .font(.system(size: 12, weight: .semibold))
            .fixedSize()
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(SpeechBubble().fill(Theme.controlFill).shadow(color: .black.opacity(0.18), radius: 2, y: 1))
            .scaleEffect(shown ? 1 : 0.6, anchor: .bottomLeading)
            .opacity(shown ? 1 : 0)
            .animation(reduceMotion ? nil : .spring(duration: 0.45, bounce: 0.45).delay(0.35), value: shown)
            .accessibilityHidden(true)
    }

    private func card(_ index: Int, padding: CGFloat) -> some View {
        let step = Self.steps[index]
        let first = index == 0
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Image(systemName: step.symbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(first ? Theme.liveInk : Theme.secondary)
                    .frame(width: 32, height: 32)
                    .background(first ? Theme.live.opacity(0.22) : Theme.controlFill, in: Circle())
                Spacer()
                Text(first ? "Start here" : "Step \(index + 1)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(first ? Theme.liveInk : Theme.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(first ? Theme.live.opacity(0.18) : Color.clear, in: Capsule())
            }
            Text(step.title).font(.system(size: 13.5, weight: .semibold))
            Text(step.detail).font(.callout).foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.leading)
        .padding(padding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.inspector, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(first ? Theme.live.opacity(0.6) : Theme.divider, lineWidth: first ? 1.5 : 1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A rounded bubble whose tail points down and left, toward the kitten.
private struct SpeechBubble: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path(roundedRect: rect, cornerRadius: 9, style: .continuous)
        path.move(to: CGPoint(x: rect.minX + 9, y: rect.maxY - 1))
        path.addLine(to: CGPoint(x: rect.minX - 3, y: rect.maxY + 6))
        path.addLine(to: CGPoint(x: rect.minX + 19, y: rect.maxY - 1))
        path.closeSubpath()
        return path
    }
}
