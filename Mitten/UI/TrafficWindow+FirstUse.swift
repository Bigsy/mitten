import AppKit
import SwiftUI

/// The first-use invitation and the Parcel sample guide.
extension TrafficWindow {
    func receiveParcelSample(_ request: UUID) {
        let context = capture.fileOpenContext
        guard capture.canOpenParcelSample else { launch.finishParcelSampleRequest(request); return }
        guard !capture.isParcelSample, store.hasRows || store.openedFileName != nil else {
            commitParcelSample(request, context: context)
            return
        }
        // A cold file open can create the SwiftUI window before its reference view attaches.
        guard let window = launch.inspectorWindow ?? NSApp.windows.first(where: {
            $0.isVisible && $0.identifier?.rawValue == "traffic"
        }) else { launch.finishParcelSampleRequest(request); return }
        launch.inspectorWindow = window
        let alert = NSAlert()
        alert.messageText = "Replace the current traffic with the Parcel sample?"
        alert.informativeText = "Save any requests you want to keep before opening the sample."
        alert.addButton(withTitle: "Open Sample")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        sampleConfirmation = alert
        alert.beginSheetModal(for: window) { response in
            // Keep the reservation until AppKit has detached the confirmation sheet.
            DispatchQueue.main.async {
                guard sampleConfirmation === alert else { return }
                sampleConfirmation = nil
                if response == .alertFirstButtonReturn {
                    commitParcelSample(request, context: context)
                } else {
                    launch.finishParcelSampleRequest(request)
                }
                reconcileStartup()
            }
        }
    }

    private func commitParcelSample(_ request: UUID, context: CaptureSession.FileOpenContext) {
        defer { launch.finishParcelSampleRequest(request) }
        guard launch.parcelSampleRequest == request, launch.document == nil, !launch.hasNativeModal,
              capture.fileOpenContext == context, capture.canOpenParcelSample else { return }
        openParcelSample(rememberFirstUse: capture.shouldOfferFirstUse)
    }

    func openParcelSample(rememberFirstUse: Bool) {
        do {
            try capture.openParcelSample(rememberFirstUse: rememberFirstUse)
            slipOpened = false
            parcelDelivered = false
            parcelGuideHidden = false
            startup.suppressAutoStart()
            pickedApp = nil
            pickedGrant = nil
            requestTask?.cancel()
            mockTask?.cancel()
        } catch { alerts.present(.file(error.localizedDescription)) }
    }

    private func startGuidedCapture() {
        guard !options.preview, transitionsAvailable, capture.canRequestCapture else { return }
        rememberLiveGuide()
        startCaptureExplicitly()
    }

    private func tryParcelSample() {
        guard transitionsAvailable else { return }
        openParcelSample(rememberFirstUse: !options.preview)
    }

    private func skipInvitation() {
        guard transitionsAvailable else { return }
        startup.suppressAutoStart()
        if !options.preview { capture.skipFirstUse() }
    }

    private func installDeveloperTools() {
        guard !options.preview, transitionsAvailable else { return }
        launch.presentDeveloperTools(.both)
    }

    func cancelSampleCapture() {
        guard transitionsAvailable, capture.phase == .starting else { return }
        capture.deferCapture()
    }

    var firstUseInvitation: some View {
        WelcomeView(canCapture: !options.preview && transitionsAvailable && capture.canRequestCapture,
                    canInstallDeveloperTools: !options.preview && transitionsAvailable,
                    trySample: tryParcelSample, captureTraffic: startGuidedCapture, skip: skipInvitation,
                    installDeveloperTools: installDeveloperTools)
            .overlay(alignment: .topTrailing) {
                CaptureSetupButton(capture: capture, options: options,
                                   certificateSheetOpen: sheets.contains(where: { $0.certificate != nil }),
                                   showCertificate: { sheet in if transitionsAvailable { sheets.present(.certificate(sheet)) } },
                                   canConfigureCapture: { transitionsAvailable })
                    .padding(.top, 12)
                    .padding(.trailing, 16)
            }
    }

    var parcelSampleBar: some View {
        let onReplay = store.selected?.id == CaptureSession.parcelReplayID
        let step = parcelDelivered ? 3 : onReplay ? 2 : slipOpened ? 1 : 0
        let title = ["A parcel bounced!", "Zero items? No wonder.", "Second try: 12 items", "Parcel delivered!"][step]
        let message = [
            "The order desk sent this one back with a 422. Open its packing slip to see what the app sent.",
            "The request asked for 0 items and the server replied “quantity must be positive”. Someone tried again: find their replay.",
            "The replay is a copy of the order with one change. Compare the two replies to see whether it shipped.",
            "Changing quantity from 0 to 12 turned the 422 into 201 Created. Once you capture your own traffic, Edit & Resend lets you do the same.",
        ][step]
        return GuideCard(steps: ["Packing slip", "Replay", "Compare"], current: step, title: title, message: message,
                         badge: "shippingbox.fill", celebrating: parcelDelivered) {
            if !parcelDelivered {
                let action = {
                    if onReplay { compareSampleRequest += 1 }
                    else if slipOpened { store.selectOriginal(CaptureSession.parcelReplayID) }
                    else {
                        store.selectOriginal(CaptureSession.parcelOriginalID)
                        slipOpened = true
                    }
                }
                Button(action: action) {
                    Label(onReplay ? "Compare with Original" : slipOpened ? "Show Replay" : "Open packing slip",
                          systemImage: onReplay ? "arrow.left.arrow.right" : slipOpened ? "arrow.clockwise" : "doc.text.magnifyingglass")
                }
                    .buttonStyle(FlatButtonStyle(kind: .primary, height: 30))
                    .modifier(ButtonKeyboardFocus(action: action))
                    .accessibilityIdentifier("parcel-guide-next")
            }
            HStack(spacing: 8) {
                parcelCaptureAction
                Button(parcelDelivered ? "Finish guide" : "Dismiss guide", action: hideParcelGuide)
                    .buttonStyle(FlatButtonStyle(kind: .quiet, height: 24))
                    .modifier(ButtonKeyboardFocus(action: hideParcelGuide))
                    .accessibilityIdentifier("parcel-guide-dismiss")
            }
        }
    }

    private func hideParcelGuide() {
        parcelGuideHidden = true
    }

    @ViewBuilder
    var parcelCaptureAction: some View {
        if capture.phase == .idle {
            Button(action: startGuidedCapture) { Label("Capture my traffic", systemImage: "dot.radiowaves.left.and.right") }
                .buttonStyle(FlatButtonStyle(kind: parcelDelivered ? .primary : .neutral, height: parcelDelivered ? 30 : 26))
                .modifier(ButtonKeyboardFocus(action: startGuidedCapture))
                .disabled(options.preview || !transitionsAvailable || !capture.canRequestCapture)
        } else if capture.phase == .starting, setupPanel?.actions.contains(.deferCapture) != true {
            Button("Cancel Capture", action: cancelSampleCapture)
                .buttonStyle(FlatButtonStyle(height: 26))
                .modifier(ButtonKeyboardFocus(action: cancelSampleCapture))
        }
    }
}
