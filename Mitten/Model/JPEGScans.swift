import Foundation

/// Counts the MCUs of every scan of a JPEG by decoding its Huffman codes, without the transform, so a scan
/// that stops early is caught even when the file still ends with EOI. Baseline, extended and progressive
/// Huffman JPEGs; arithmetic, lossless and hierarchical ones are left to ImageIO.
struct JPEGScans {
    typealias Bytes = UnsafeBufferPointer<UInt8>

    struct Huffman {
        /// For codes of up to 8 bits: (length << 8) | symbol, or 0.
        var fast = [UInt16](repeating: 0, count: 256)
        var maxcode = [Int](repeating: -1, count: 17)
        var mincode = [Int](repeating: 0, count: 17)
        var first = [Int](repeating: 0, count: 17)
        var symbols: [UInt8] = []

        init?(counts: [Int], symbols: [UInt8]) {
            self.symbols = symbols
            var code = 0, index = 0
            for length in 1...16 {
                let count = counts[length - 1]
                first[length] = index
                mincode[length] = code
                if count > 0 {
                    maxcode[length] = code + count - 1
                    guard maxcode[length] < 1 << length else { return nil }
                    if length <= 8 {
                        for value in code...(code + count - 1) {
                            let symbol = UInt16(symbols[index + value - code])
                            let start = value << (8 - length)
                            for slot in start..<(start + (1 << (8 - length))) { fast[slot] = UInt16(length) << 8 | symbol }
                        }
                    }
                }
                code = (code + count) << 1
                index += count
            }
        }
    }

    struct Component {
        let id: Int
        let h: Int
        let v: Int
        var blocksWide = 0
        var blocksHigh = 0
        /// For AC scans: one bit per coefficient that is already nonzero, per block.
        var nonzero: [UInt64] = []
    }

    enum Stop: Error { case truncated, damaged, tooComplex }

    let bytes: Bytes
    let blockLimit: Int
    var position = 2
    var buffer: UInt64 = 0
    var bits = 0
    var atMarker = false
    var dc = [Huffman?](repeating: nil, count: 4)
    var ac = [Huffman?](repeating: nil, count: 4)
    var components: [Component] = []
    var progressive = false
    var restart = 0
    var width = 0
    var height = 0
    var scannedBlocks = 0

    init(_ bytes: Bytes, blockLimit: Int) {
        self.bytes = bytes
        self.blockLimit = blockLimit
    }

    mutating func check() throws -> ImageIntegrity {
        guard bytes.count >= 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return .damaged }
        do {
            while true {
                try Task.checkCancellation()
                // Find the next marker, skipping fill bytes and, as libjpeg does, stray bytes and stuffed zeros.
                while position < bytes.count,
                      bytes[position] != 0xFF || (position + 1 < bytes.count && bytes[position + 1] == 0x00) {
                    if position & 0x3FFF < 2 { try Task.checkCancellation() }
                    position += bytes[position] == 0xFF ? 2 : 1
                }
                while position + 1 < bytes.count, bytes[position + 1] == 0xFF { position += 1 }
                guard position + 1 < bytes.count else { return .truncated }
                let marker = bytes[position + 1]
                position += 2
                switch marker {
                case 0xD9: return .whole
                case 0x01, 0xD0...0xD7: continue
                case 0xD8: return .damaged
                default: break
                }
                guard position + 2 <= bytes.count else { return .truncated }
                let length = ImageIntegrity.be16(bytes, position)
                guard length >= 2 else { return .damaged }
                guard position + length <= bytes.count else { return .truncated }
                let segment = position + 2
                let end = position + length
                switch marker {
                case 0xC4: try huffmanTables(segment, end)
                case 0xDD: restart = end - segment >= 2 ? ImageIntegrity.be16(bytes, segment) : 0
                case 0xC0, 0xC1, 0xC2:
                    progressive = marker == 0xC2
                    try frame(segment, end)
                    // Height from a later DNL marker: rare, and left to ImageIO.
                    if height == 0 { return .whole }
                case 0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF: return .whole
                case 0xDA:
                    position = end
                    try scan(segment, end)
                    continue
                default: break
                }
                position = end
            }
        } catch Stop.truncated {
            return .truncated
        } catch Stop.damaged {
            return .damaged
        } catch Stop.tooComplex {
            return .tooComplex
        }
    }

    private mutating func huffmanTables(_ start: Int, _ end: Int) throws {
        var at = start
        while at < end {
            guard at + 17 <= end else { throw Stop.damaged }
            let kind = Int(bytes[at] >> 4), slot = Int(bytes[at] & 0x0F)
            let counts = (0..<16).map { Int(bytes[at + 1 + $0]) }
            let total = counts.reduce(0, +)
            guard kind <= 1, slot <= 3, at + 17 + total <= end,
                  let table = Huffman(counts: counts, symbols: Array(bytes[(at + 17)..<(at + 17 + total)])) else { throw Stop.damaged }
            if kind == 0 { dc[slot] = table } else { ac[slot] = table }
            at += 17 + total
        }
    }

    private mutating func frame(_ start: Int, _ end: Int) throws {
        guard end - start >= 6 else { throw Stop.damaged }
        height = ImageIntegrity.be16(bytes, start + 1)
        width = ImageIntegrity.be16(bytes, start + 3)
        let count = Int(bytes[start + 5])
        guard width > 0, count > 0, start + 6 + count * 3 <= end else { throw Stop.damaged }
        guard height == 0 || width <= ImageLoader.pixelLimit / height else { throw Stop.tooComplex }
        components = (0..<count).map { index in
            let at = start + 6 + index * 3
            return Component(id: Int(bytes[at]), h: max(1, Int(bytes[at + 1] >> 4)), v: max(1, Int(bytes[at + 1] & 0x0F)))
        }
        let hmax = components.map(\.h).max()!, vmax = components.map(\.v).max()!
        for index in components.indices {
            let component = components[index]
            components[index].blocksWide = ((width * component.h + hmax - 1) / hmax + 7) / 8
            components[index].blocksHigh = ((height * component.v + vmax - 1) / vmax + 7) / 8
        }
    }

    private mutating func scan(_ start: Int, _ end: Int) throws {
        guard !components.isEmpty, end - start >= 1 else { throw Stop.damaged }
        let count = Int(bytes[start])
        guard count >= 1, count <= 4, start + 1 + count * 2 + 3 <= end else { throw Stop.damaged }
        var members: [(index: Int, dc: Int, ac: Int)] = []
        for index in 0..<count {
            let at = start + 1 + index * 2
            guard let component = components.firstIndex(where: { $0.id == Int(bytes[at]) }) else { throw Stop.damaged }
            members.append((component, Int(bytes[at + 1] >> 4) & 3, Int(bytes[at + 1] & 0x0F) & 3))
        }
        let parameters = start + 1 + count * 2
        let ss = Int(bytes[parameters]), se = Int(bytes[parameters + 1]), ah = Int(bytes[parameters + 2] >> 4)
        guard ss <= se, se <= 63 else { throw Stop.damaged }
        if !progressive { guard ss == 0 else { throw Stop.damaged } }
        let hmax = components.map(\.h).max()!, vmax = components.map(\.v).max()!
        let units: Int
        if count == 1 {
            let component = components[members[0].index]
            units = component.blocksWide * component.blocksHigh
        } else {
            units = ((width + 8 * hmax - 1) / (8 * hmax)) * ((height + 8 * vmax - 1) / (8 * vmax))
        }
        let blocksInUnit = members.map { member in
            let component = components[member.index]
            return count == 1 ? 1 : component.h * component.v
        }
        // Each block visits at most 64 coefficients. Charge the whole scan before allocating or walking it.
        scannedBlocks += units * blocksInUnit.reduce(0, +)
        let budget = min(blockLimit, 2_000_000 + bytes.count * 4 + width * height / 4)
        guard scannedBlocks <= budget else { throw Stop.tooComplex }
        let dcScan = progressive && ss == 0
        let acScan = progressive && ss > 0
        if acScan {
            guard count == 1 else { throw Stop.damaged }
            let index = members[0].index
            if components[index].nonzero.isEmpty {
                components[index].nonzero = [UInt64](repeating: 0, count: components[index].blocksWide * components[index].blocksHigh)
            }
        }
        buffer = 0
        bits = 0
        atMarker = false
        var eobrun = 0
        for unit in 0..<units {
            if unit & 0xFFF == 0 { try Task.checkCancellation() }
            if restart > 0, unit > 0, unit % restart == 0 {
                try nextRestart()
                eobrun = 0
            }
            for (member, blocks) in zip(members, blocksInUnit) {
                for _ in 0..<blocks {
                    if dcScan {
                        if ah == 0 { try skip(decode(table(dc[member.dc]))) } else { try skip(1) }
                    } else if acScan {
                        try acBlock(component: member.index, block: unit, table: table(ac[member.ac]), ss: ss, se: se,
                                    refining: ah > 0, eobrun: &eobrun)
                    } else {
                        try sequentialBlock(dc: table(dc[member.dc]), ac: table(ac[member.ac]))
                    }
                }
            }
        }
    }

    private func table(_ table: Huffman?) throws -> Huffman {
        guard let table else { throw Stop.damaged }
        return table
    }

    private mutating func sequentialBlock(dc: Huffman, ac: Huffman) throws {
        try skip(decode(dc))
        var k = 1
        while k < 64 {
            let rs = try decode(ac)
            let run = rs >> 4, size = rs & 15
            if size == 0 {
                if run != 15 { return }
                k += 16
            } else {
                k += run
                try skip(size)
                k += 1
            }
        }
    }

    /// One block of a progressive AC scan, first pass or refinement, as libjpeg reads it.
    private mutating func acBlock(component: Int, block: Int, table: Huffman, ss: Int, se: Int, refining: Bool,
                                  eobrun: inout Int) throws {
        var nonzero = components[component].nonzero[block]
        defer { components[component].nonzero[block] = nonzero }
        func isSet(_ k: Int) -> Bool { nonzero & (1 << UInt64(k)) != 0 }
        if !refining {
            if eobrun > 0 {
                eobrun -= 1
                return
            }
            var k = ss
            while k <= se {
                let rs = try decode(table)
                let run = rs >> 4, size = rs & 15
                if size == 0 {
                    if run < 15 {
                        eobrun = 1 << run
                        if run > 0 { eobrun += try read(run) }
                        eobrun -= 1
                        return
                    }
                    k += 16
                } else {
                    k += run
                    guard k <= 63 else { throw Stop.damaged }
                    try skip(size)
                    nonzero |= 1 << UInt64(k)
                    k += 1
                }
            }
            return
        }
        var k = ss
        if eobrun == 0 {
            while k <= se {
                let rs = try decode(table)
                var run = rs >> 4
                let size = rs & 15
                if size != 0 {
                    try skip(1)
                } else if run != 15 {
                    eobrun = 1 << run
                    if run > 0 { eobrun += try read(run) }
                    break
                }
                while k <= se {
                    if isSet(k) {
                        try skip(1)
                    } else {
                        run -= 1
                        if run < 0 { break }
                    }
                    k += 1
                }
                if size != 0 {
                    guard k <= 63 else { throw Stop.damaged }
                    nonzero |= 1 << UInt64(k)
                }
                k += 1
            }
        }
        if eobrun > 0 {
            while k <= se {
                if isSet(k) { try skip(1) }
                k += 1
            }
            eobrun -= 1
        }
    }

    // MARK: Bits

    /// Moves whole bytes of entropy-coded data into the buffer, removing stuffed zeros, until a marker.
    private mutating func fill() {
        while bits <= 56, !atMarker, position < bytes.count {
            let byte = bytes[position]
            if byte == 0xFF {
                guard position + 1 < bytes.count else {
                    atMarker = true
                    return
                }
                if bytes[position + 1] != 0x00 {
                    atMarker = true
                    return
                }
                position += 2
            } else {
                position += 1
            }
            buffer = buffer << 8 | UInt64(byte)
            bits += 8
        }
    }

    private mutating func read(_ count: Int) throws -> Int {
        guard count > 0 else { return 0 }
        if bits < count { fill() }
        // The scan's data ran out before its last block: it stops early.
        guard bits >= count else { throw Stop.truncated }
        bits -= count
        return Int((buffer >> UInt64(bits)) & ((1 << UInt64(count)) - 1))
    }

    private mutating func skip(_ count: Int) throws {
        _ = try read(count)
    }

    private mutating func decode(_ table: Huffman) throws -> Int {
        if bits < 16 { fill() }
        if bits >= 8 {
            let entry = table.fast[Int((buffer >> UInt64(bits - 8)) & 0xFF)]
            if entry != 0 {
                bits -= Int(entry >> 8)
                return Int(entry & 0xFF)
            }
        }
        var code = 0
        for length in 1...16 {
            code = code << 1 | (try read(1))
            if table.maxcode[length] >= 0, code <= table.maxcode[length] {
                return Int(table.symbols[table.first[length] + code - table.mincode[length]])
            }
        }
        throw Stop.damaged
    }

    /// The restart marker after an interval: the rest of its last byte is padding.
    private mutating func nextRestart() throws {
        buffer = 0
        bits = 0
        atMarker = false
        while position < bytes.count, bytes[position] != 0xFF { position += 1 }
        while position + 1 < bytes.count, bytes[position + 1] == 0xFF { position += 1 }
        guard position + 1 < bytes.count else { throw Stop.truncated }
        let marker = bytes[position + 1]
        guard (0xD0...0xD7).contains(marker) else {
            throw marker == 0xD9 ? Stop.truncated : Stop.damaged
        }
        position += 2
    }
}
