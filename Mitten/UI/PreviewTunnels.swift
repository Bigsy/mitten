#if DEBUG
import Foundation

/// Preview rows for an All Apps presentation with tunnel rows (open, closed,
/// raw TCP, failed) beside decrypted requests from several apps. Launched with --tunnel-preview, usually
/// with --empty-preview and --select <row ID>.
enum PreviewTunnels {
    static let session = "preview-all-apps"

    @MainActor
    static func seed(_ store: FlowStore, fallbackSession: String = session) {
        let session = store.sessionID ?? fallbackSession
        if store.sessionID == nil { store.begin(session) }
        let now = Date().timeIntervalSince1970
        let chrome = #""origin":{"pid":812,"pidVersion":3,"path":"/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Versions/1/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"}"#
        let curl = #""origin":{"pid":4120,"pidVersion":9,"path":"/usr/bin/curl"}"#
        let node = #""origin":{"pid":3307,"pidVersion":2,"path":"/opt/homebrew/bin/node"}"#
        let mail = #""origin":{"pid":615,"pidVersion":1,"path":"/System/Applications/Mail.app/Contents/MacOS/Mail"}"#
        let lines = [
            #"{"v":1,"type":"tunnel","sessionID":"\#(session)","flowID":"tunnel-open","state":"open","protocol":"tls","key":"www.example.com","port":443,"sni":"www.example.com","alpn":["h2","http/1.1"],"started":\#(now - 42),"sent":18342,"received":2483211,\#(chrome),"destination":"203.0.113.14:443","upstream":{"local":"192.0.2.25:50412","remote":"203.0.113.14:443"}}"#,
            #"{"v":1,"type":"request","sessionID":"\#(session)","flowID":"request-orders","method":"GET","url":"https://api.parcel.test/v1/orders?limit=20","started":\#(now - 30),\#(curl),"request":{"headers":[["Host","api.parcel.test"],["Accept","application/json"]],"body":{"kind":"empty","byteCount":0}}}"#,
            #"{"v":1,"type":"response","sessionID":"\#(session)","flowID":"request-orders","method":"GET","url":"https://api.parcel.test/v1/orders?limit=20","started":\#(now - 30),"ended":\#(now - 29.86),"status":200,"statusReason":"OK","response":{"headers":[["Content-Type","application/json"]],"body":{"kind":"text","mime":"application/json","text":"{\"orders\":[]}","byteCount":13}}}"#,
            #"{"v":1,"type":"tunnel","sessionID":"\#(session)","flowID":"tunnel-closed","state":"open","protocol":"tls","key":"imap.mail.example","port":443,"sni":"imap.mail.example","alpn":["http/1.1"],"started":\#(now - 25),\#(mail),"destination":"203.0.113.40:443"}"#,
            #"{"v":1,"type":"tunnel","sessionID":"\#(session)","flowID":"tunnel-closed","state":"closed","started":\#(now - 25),"ended":\#(now - 21.4),"sent":4210,"received":91877,"upstream":{"local":"192.0.2.25:50433","remote":"203.0.113.40:443"}}"#,
            #"{"v":1,"type":"tunnel","sessionID":"\#(session)","flowID":"tunnel-raw","state":"open","protocol":"tcp","key":"192.0.2.10","port":8080,"started":\#(now - 18),\#(node),"destination":"192.0.2.10:8080"}"#,
            #"{"v":1,"type":"tunnel","sessionID":"\#(session)","flowID":"tunnel-raw","state":"closed","started":\#(now - 18),"ended":\#(now - 17.2),"sent":512,"received":2048}"#,
            #"{"v":1,"type":"tunnel","sessionID":"\#(session)","flowID":"tunnel-error","state":"open","protocol":"tls","key":"[2001:db8::7]","port":8443,"started":\#(now - 9),\#(curl),"destination":"[2001:db8::7]:8443"}"#,
            #"{"v":1,"type":"tunnel","sessionID":"\#(session)","flowID":"tunnel-error","state":"error","started":\#(now - 9),"ended":\#(now - 8.9),"sent":517,"received":0,"reason":"Connection reset by peer"}"#,
        ]
        let decoder = JSONDecoder()
        let frames = lines.compactMap { try? decoder.decode(FlowEvent.self, from: Data($0.utf8)) }.map(EventFrame.event)
        store.apply(frames, from: session)
    }
}
#endif
