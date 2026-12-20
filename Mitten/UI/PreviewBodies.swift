#if DEBUG
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
import zlib

extension PreviewFixture {
    /// The preview's complete bodies: a 5 MiB JSON document sent with gzip (over the inspector's 4 MiB), a
    /// 0.9 MiB one shown whole and formatted, an export cut at the 64 MiB per-body cap, a download
    /// interrupted mid-way, the order's bodies, and for the Hex and Image views a PNG shipping label, a JPEG
    /// sent with gzip, a JPEG cut short, and a 64 MiB binary archive kept to the cap.
    nonisolated static func writeBodies(_ bodies: BodySpool, session: String = session) -> (events: [FlowEvent], records: [StoredRecord]) {
        var records: [StoredRecord] = []
        var events: [FlowEvent] = []
        func keep(_ id: String, _ side: StoredRecord.Side, _ contents: Data, complete: Bool = true,
                  reason: StoredBody.Reason? = nil, encoding: String? = nil) {
            let record = StoredRecord(flowID: id, side: side, bytes: contents.count, complete: complete, reason: reason, encoding: encoding)
            guard (try? bodies.write(record.name, contents: contents)) == record.diskBytes else { return }
            records.append(record)
        }
        func preview(_ id: String, _ data: Data, mime: String, coding: String? = nil, length: Int? = nil) {
            let text = String(decoding: data.prefix(BodyPreview.limit), as: UTF8.self)
            var headers = [Header("Content-Type", mime)]
            if let coding { headers.append(Header("Content-Encoding", coding)) }
            if let length { headers.append(Header("Content-Length", String(length))) }
            var event = FlowEvent(sessionID: session, type: .response, flowID: id, status: 200, statusReason: "OK",
                                  response: .init(headers: headers, body: .init(kind: .text, text: text, truncated: true,
                                                                                mime: mime.components(separatedBy: ";")[0],
                                                                                byteCount: length)))
            event.ended = 1_000 + Double(id.split(separator: "-").last.flatMap { Double($0) } ?? 0) + 0.042
            events.append(event)
        }
        keep("order-17", .request, Data(request.utf8))
        keep("order-17", .response, Data(response.utf8))
        let shipments = shipmentsDocument(count: 27_000)
        let coded = gzip(shipments)
        preview("parcel-0", shipments, mime: "application/json; charset=utf-8", coding: "gzip", length: coded.count)
        keep("parcel-0", .response, coded, encoding: "gzip")
        let export = exportDocument(bytes: BodyFormat.plaintextLimit(BodySpoolPolicy.current.bodyLimit))
        preview("parcel-5", export, mime: "text/csv; charset=utf-8")
        keep("parcel-5", .response, export, complete: false, reason: .bodyLimit)
        let members = shipmentsDocument(count: 4_500)
        let codedMembers = gzip(members)
        preview("parcel-13", members, mime: "application/json", coding: "gzip", length: codedMembers.count)
        keep("parcel-13", .response, codedMembers, encoding: "gzip")
        preview("parcel-12", shipments, mime: "application/json", length: shipments.count)
        keep("parcel-12", .response, shipments.prefix(182_044), complete: false, reason: .interrupted)
        func binary(_ id: String, mime: String, coding: String? = nil, length: Int) {
            var headers = [Header("Content-Type", mime), Header("Content-Length", String(length))]
            if let coding { headers.append(Header("Content-Encoding", coding)) }
            var event = FlowEvent(sessionID: session, type: .response, flowID: id, status: 200, statusReason: "OK",
                                  response: .init(headers: headers, body: .init(kind: .binary, mime: mime, byteCount: length)))
            event.ended = 1_000 + Double(id.split(separator: "-").last.flatMap { Double($0) } ?? 0) + 0.042
            events.append(event)
        }
        let label = shippingLabel()
        binary("parcel-7", mime: "image/png", length: label.count)
        keep("parcel-7", .response, label)
        let photo = gzip(depotPhoto())
        binary("parcel-27", mime: "image/jpeg", coding: "gzip", length: photo.count)
        keep("parcel-27", .response, photo, encoding: "gzip")
        let depotPreview = depotPhoto(type: .gif)
        binary("parcel-36", mime: "image/gif", length: depotPreview.count)
        keep("parcel-36", .response, depotPreview)
        let cut = depotPhoto().prefix(9_000)
        binary("parcel-16", mime: "image/jpeg", length: cut.count)
        keep("parcel-16", .response, cut)
        let archive = archiveBytes(BodyFormat.plaintextLimit(BodySpoolPolicy.current.bodyLimit))
        binary("parcel-19", mime: "application/zip", length: 80 << 20)
        keep("parcel-19", .response, archive, complete: false, reason: .bodyLimit)
        return (events, records)
    }

    /// A 1200 × 800 PNG shipping label: an address block, a route code and a barcode.
    nonisolated static func shippingLabel() -> Data {
        let width = 1_200, height = 800
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return Data() }
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 0.07, green: 0.08, blue: 0.09, alpha: 1)
        context.fill(CGRect(x: 40, y: 700, width: 1_120, height: 60))
        context.setStrokeColor(red: 0.07, green: 0.08, blue: 0.09, alpha: 1)
        context.setLineWidth(6)
        context.stroke(CGRect(x: 20, y: 20, width: 1_160, height: 760))
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        var x = 80
        while x < 1_120 {
            seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
            let bar = Int(seed % 4) + 2
            if seed % 3 != 0 { context.fill(CGRect(x: x, y: 60, width: bar * 2, height: 220)) }
            x += bar * 2 + 3
        }
        func text(_ string: String, size: CGFloat, at point: CGPoint, white: Bool = false) {
            let font = CTFontCreateWithName("Menlo-Bold" as CFString, size, nil)
            let colour = CGColor(gray: white ? 1 : 0.07, alpha: 1)
            let attributed = NSAttributedString(string: string, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): colour,
            ])
            context.textPosition = point
            CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
        }
        text("PARCEL  ·  NEXT DAY  ·  1 OF 1", size: 34, at: CGPoint(x: 60, y: 716), white: true)
        text("DEPOT 40  BRISTOL", size: 44, at: CGPoint(x: 60, y: 600))
        text("Shipment shp_000130", size: 34, at: CGPoint(x: 60, y: 530))
        text("To: Test Recipient, 1 Example Street", size: 30, at: CGPoint(x: 60, y: 470))
        text("BS99 9AA  ·  Weight 2.4 kg", size: 30, at: CGPoint(x: 60, y: 420))
        text("BS-40-130", size: 72, at: CGPoint(x: 680, y: 300))
        return encode(context.makeImage(), type: UTType.png.identifier)
    }

    /// A 960 × 640 depot shelf image in the selected format.
    nonisolated static func depotPhoto(type: UTType = .jpeg) -> Data {
        let width = 960, height = 640
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let gradient = CGGradient(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, colorComponents: [
                0.13, 0.35, 0.76, 1, 0.96, 0.63, 0.34, 1,
              ], locations: [0, 1], count: 2) else { return Data() }
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
        for index in 0..<6 {
            context.setFillColor(red: 0.95, green: 0.93, blue: 0.88, alpha: 0.85)
            context.fill(CGRect(x: 80 + index * 140, y: 120 + (index % 2) * 60, width: 110, height: 150 + index * 30))
        }
        context.setFillColor(red: 0.07, green: 0.42, blue: 0.21, alpha: 0.9)
        context.fillEllipse(in: CGRect(x: 640, y: 380, width: 220, height: 220))
        return encode(context.makeImage(), type: type.identifier)
    }

    nonisolated static func encode(_ image: CGImage?, type: String) -> Data {
        guard let image else { return Data() }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) else { return Data() }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : Data()
    }

    /// An archive-like body: a zip local file header, then bytes that look random, so every Hex row differs.
    nonisolated static func archiveBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { buffer in
            let words = buffer.bindMemory(to: UInt64.self)
            var seed: UInt64 = 0x2545_F491_4F6C_DD1D
            for index in words.indices {
                seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
                words[index] = seed
            }
        }
        let header: [UInt8] = [0x50, 0x4B, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00, 0x08, 0x00]
            + Array("exports/2026-12-02/shipments.csv".utf8)
        data.replaceSubrange(0..<header.count, with: header)
        return data
    }

    nonisolated static func shipmentsDocument(count: Int) -> Data {
        let statuses = ["in_transit", "delivered", "label_created", "out_for_delivery"]
        let cities = ["Bristol", "Leeds", "Glasgow", "Cardiff", "Belfast", "Norwich"]
        var text = "["
        text.reserveCapacity(count * 240)
        for index in 0..<count {
            if index > 0 { text += "," }
            let id = String(format: "%06d", index)
            text += "{\"id\":\"shp_\(id)\",\"status\":\"\(statuses[index % 4])\",\"carrier\":\"parcel\","
            text += "\"weight_kg\":\(Double(index % 97) / 10),\"to\":{\"city\":\"\(cities[index % 6])\","
            text += "\"postcode\":\"BS\(index % 99) \(index % 9)AA\"},\"events\":[{\"at\":\"2026-12-0\(1 + index % 9)T0\(index % 10):15:00Z\","
            text += "\"note\":\"Scanned at depot \(index % 40)\"}]}"
        }
        return Data((text + "]").utf8)
    }

    nonisolated static func exportDocument(bytes: Int) -> Data {
        // One block of rows, repeated: building 64 MiB row by row is slow in a Debug build.
        var block = Data()
        for index in 0..<8_192 {
            let id = String(format: "%08d", index)
            block.append(contentsOf: "shp_\(id),in_transit,Bristol,\(index % 97).\(index % 10),2026-12-02T10:15:00Z\n".utf8)
        }
        var data = Data("shipment,status,city,weight_kg,updated\n".utf8)
        data.reserveCapacity(bytes + block.count)
        while data.count < bytes { data.append(block) }
        return data.prefix(bytes)
    }

    /// gzip with the system zlib, as a server would send it.
    nonisolated static func gzip(_ data: Data) -> Data {
        var stream = z_stream()
        guard deflateInit2_(&stream, 6, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION,
                            Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return Data() }
        defer { deflateEnd(&stream) }
        var output = Data(count: Int(deflateBound(&stream, uLong(data.count))))
        let status = data.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { buffer in
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(input.count)
                stream.next_out = buffer.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(buffer.count)
                return deflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END else { return Data() }
        output.count = Int(stream.total_out)
        return output
    }
}
#endif
