import SwiftUI

/// The strips between the toolbar and the traffic: the sample, guides, problems and things waiting for the user.
extension TrafficWindow {
    @ViewBuilder func banners(panel: CaptureSetupPanel.State?) -> some View {
        if capture.isParcelSample && !liveGuideAvailable {
            if parcelGuideHidden {
                HStack {
                    Label("Parcel sample", systemImage: "shippingbox").font(Theme.control)
                    Button("Show guide") { parcelGuideHidden = false }
                        .buttonStyle(FlatButtonStyle(kind: .quiet, height: 22))
                    Spacer()
                    parcelCaptureAction
                }
                .bannerStrip(horizontal: 14, vertical: 6, background: Theme.chrome)
            } else {
                parcelSampleBar
            }
        }
        if panel == nil, let issue = capture.issue {
            CaptureIssueBanner(issue: issue, capture: capture, startCapture: startCaptureExplicitly,
                               showProject: showProject, guided: liveGuideAvailable)
        }
        #if DEBUG
        if let busyPreviewIssue {
            Label(busyPreviewIssue, systemImage: "exclamationmark.circle")
                .font(Theme.control)
                .foregroundStyle(Theme.failure)
                .frame(maxWidth: .infinity, alignment: .leading)
                .bannerStrip()
                .accessibilityIdentifier("busy-preview-issue")
        }
        #endif
        if let progress = options.liveGuidePreview {
            LiveCaptureGuide(progress: progress, start: progress == .start ? {} : nil,
                             unlockHTTPS: progress.unlocksHTTPS ? {} : nil, dismiss: {}).disabled(true)
        } else if liveGuideAvailable, launch.document == nil, launch.parcelSampleRequest == nil {
            liveGuideBar(panel)
        }
        if capture.capturesApps, let error = capture.policyError {
            NoticeStrip(button: "Dismiss", action: { capture.dismissPolicyError() }) {
                Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.failure)
                    .accessibilityHidden(true)
                Text(error)
            }
        }
        if let inspectionNotice {
            NoticeStrip(button: "Dismiss", action: { self.inspectionNotice = nil }) { Text(verbatim: inspectionNotice) }
                .accessibilityIdentifier("https-inspection-notice")
        }
        if capture.phase == .live, capture.capturesApps, !capture.developmentCATrusted,
           !capture.developmentHTTPS.apps.isEmpty || capture.developmentHTTPS.services?.isEmpty == false {
            NoticeStrip(button: "Review Certificate…", action: { showCertificate(.setup) }) {
                Label("Saved HTTPS grants are waiting for CA trust.", systemImage: "lock")
            }
        }
        CaptureDiagnostics(store: store)
        if let bodySave { BodySaveBar(job: bodySave) }
        if let pickedHTTPS, pickedGrant != nil {
            HStack {
                Spacer(minLength: 0)
                Button(pickedHTTPS.saved ? "Review HTTPS for This App…" : "Enable HTTPS for This App…",
                       action: reviewPickedHTTPS)
                    .accessibilityIdentifier("picked-app-https")
            }
            .font(Theme.control)
            .bannerStrip(vertical: 5)
        }
    }
}

/// A message with one button at the end of its strip.
private struct NoticeStrip<Message: View>: View {
    let button: String
    let action: () -> Void
    @ViewBuilder let message: Message

    var body: some View {
        HStack {
            message
            Spacer()
            Button(button, action: action)
        }
        .font(Theme.control)
        .bannerStrip()
    }
}
