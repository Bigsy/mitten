import Foundation
@testable import Mitten

/// Engine event lines, byte for byte as the engine writes them, for tests that only need the engine to say
/// something. Tests of the decoder keep their literal lines.
enum WireLine {
    /// `fields` continues the object, each field with its leading comma.
    static func event(_ type: String, _ session: String, _ fields: String = "") -> String {
        #"{"v":1,"type":"\#(type)","sessionID":"\#(session)"\#(fields)}"#
    }

    static func ready(_ session: String, _ fields: String = "") -> String {
        event("ready", session, fields)
    }

    static func diagnostic(_ session: String, _ category: String) -> String {
        event("diagnostic", session, #","category":"\#(category)""#)
    }

    static func answer(_ session: String, id: String, error: String? = nil) -> String {
        event("answer", session, #","id":"\#(id)","ok":\#(error == nil)"# + (error.map { #","error":"\#($0)""# } ?? ""))
    }

    static func stored(_ session: String, _ record: StoredRecord) -> String {
        event("stored", session, #","bodies":[{"flowID":"\#(record.flowID)","side":"\#(record.side.rawValue)","bytes":\#(record.bytes),"diskBytes":\#(record.diskBytes),"complete":\#(record.complete)}]"#)
    }
}
