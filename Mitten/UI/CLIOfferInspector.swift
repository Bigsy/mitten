import SwiftUI

/// A separately owned inspector inside CLI Access. It never borrows table selection or navigation actions.
struct CLIOfferInspector: View {
    let capture: CaptureSession
    let access: CLIInspector
    let target: CLIOffers.Target
    let done: () -> Void
    @State var requestTab = MessagePane.Tab.headers
    @State var responseTab = MessagePane.Tab.headers

    var body: some View {
        SheetScaffold(title: "Offered Request", subtitle: "Current retained request · Read-only · Your traffic view stays unchanged") {
            if let flow = access.offeredFlow(target) {
                let spool = capture.store.bodySpool(for: flow)
                TrafficInspector(flow: flow, target: capture.store.target ?? flow.origin,
                                 presentationID: target.presentation,
                                 fieldSearchIsCurrent: {
                                     guard let current = access.offeredFlow(target),
                                           capture.store.bodySpool(for: current)?.id == spool?.id else { return false }
                                     return JSONFieldAvailability.sameRepresentation(flow.response, current.response)
                                 }, bodyIsCurrent: { side, message in
                                     guard let current = access.offeredFlow(target),
                                           capture.store.bodySpool(for: current)?.id == spool?.id
                                     else { return false }
                                     return JSONFieldAvailability.sameRepresentation(message,
                                         side == .request ? current.request : current.response)
                                 }, diskBodyIsCurrent: { request in
                                     access.offeredBodyIsCurrent(target, request: request, spoolID: spool?.id)
                                 }, observeReadInvalidation: { [offers = access.offers, weak access, target] invalidate in
                                     offers.observeReads(for: target, isCurrent: { [weak access] in
                                         access?.offeredFlow(target) != nil
                                     }, invalidate: invalidate)
                                 }, removeReadObserver: { [offers = access.offers] in offers.removeReadObserver($0) },
                                 multipartIsCurrent: { job in
                                     job.isCurrent(flow: access.offeredFlow(target), in: capture.store)
                                 }, readOnly: true, requestTab: $requestTab, responseTab: $responseTab,
                                 completeBodies: capture.store.completeBodies(for: flow),
                                 bodies: spool, live: capture.store.sessionID != nil)
                    .id(target.id)
            } else {
                Text("This request is no longer available. The offer expired, access ended, or the request was removed.")
                    .accessibilityIdentifier("cli-offer-unavailable")
            }
        } footer: {
            Spacer()
            Button("Done", action: done)
                .keyboardShortcut(.cancelAction)
                .buttonStyle(FlatButtonStyle(height: 28))
        }
        // Fixed, because it replaces the CLI Access form in an open sheet. See `resizableSheet`.
        .frame(width: 860, height: 560)
    }
}
