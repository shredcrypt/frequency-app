import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Byte-level container checks for clean copies. ImageIO/AVFoundation write small technical
/// metadata blocks of their own (for example an EXIF block or a Photoshop IRB in JPEG, an eXIf
/// chunk in PNG, an Exif item in HEIC). This rewrites the finished file so only the picture/sound
/// data and the smallest decoding instructions remain, and refuses to hand back a file if the
/// check fails.
enum CleanForensics {
    enum Kind: String {
        case jpeg, png, heic, mp4
    }

    enum Failure: LocalizedError, Equatable {
        case damaged(String)
        case stillHasHiddenData(String)

        var errorDescription: String? {
            switch self {
            case .damaged(let why): return "The copy couldn't be checked: \(why)"
            case .stillHasHiddenData(let why): return "The copy still had hidden data (\(why)), so it wasn't saved."
            }
        }
    }

    /// Cleans the container bytes of a finished JPEG/PNG/HEIC/MP4 and verifies the result.
    /// Returns the exact bytes to write; throws if the container is unknown, damaged or dirty.
    static func sanitize(_ data: Data, kind: Kind) throws -> Data {
        switch kind {
        case .jpeg: return try sanitizeJPEG(data)
        case .png: return try sanitizePNG(data)
        case .heic: return try sanitizeHEIC(data)
        case .mp4: return try sanitizeMP4(data)
        }
    }

    /// Checks that no metadata segments/chunks/items or trailing bytes remain.
    static func verify(_ data: Data, kind: Kind) throws {
        switch kind {
        case .jpeg: try verifyJPEG(data)
        case .png: try verifyPNG(data)
        case .heic: try verifyHEIC(data)
        case .mp4: try verifyMP4(data)
        }
    }

    /// Removes every macOS extended attribute (quarantine, Finder tags, custom key/value data).
    static func stripExtendedAttributes(_ url: URL) {
        #if canImport(Darwin)
        let path = url.path
        let size = listxattr(path, nil, 0, 0)
        guard size > 0 else { return }
        var buffer = [CChar](repeating: 0, count: size)
        let got = listxattr(path, &buffer, size, 0)
        guard got > 0 else { return }
        var names = [String]()
        var i = 0
        while i < got {
            let end = (i..<got).first(where: { buffer[$0] == 0 }) ?? got
            if end > i { names.append(String(decoding: buffer[i..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)) }
            i = end + 1
        }
        for name in names { _ = removexattr(path, name, 0) }
        #endif
    }

    // MARK: - JPEG

    /// Keeps only the decoding essentials: JFIF header, quantisation/Huffman tables, frame header,
    /// restart interval, scan data and EOI. Drops all APPn (EXIF, XMP, ICC, Photoshop IRB), COM
    /// comments, and any trailing bytes after EOI.
    private static func sanitizeJPEG(_ data: Data) throws -> Data {
        guard data.count >= 4, data[0] == 0xFF, data[1] == 0xD8 else { throw Failure.damaged("not a JPEG") }
        var out = Data([0xFF, 0xD8])
        // A fixed, universal JFIF header: no density, no thumbnail, nothing about the source.
        out.append(contentsOf: [0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00,
                                0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00])
        var i = 2
        var keptFrame = false
        var sawScan = false
        while i < data.count {
            guard data[i] == 0xFF else { throw Failure.damaged("bad JPEG marker at \(i)") }
            while i < data.count, data[i] == 0xFF { i += 1 }
            guard i < data.count else { throw Failure.damaged("JPEG ended in a marker") }
            let marker = data[i]
            i += 1
            if marker == 0xD9 { // EOI: nothing after this is part of the picture.
                out.append(contentsOf: [0xFF, 0xD9])
                try verifyJPEG(out)
                return out
            }
            if marker == 0x01 || (0xD0...0xD7).contains(marker) { continue }
            guard i + 2 <= data.count else { throw Failure.damaged("short JPEG segment") }
            let length = Int(readU16(data, i))
            guard length >= 2, i + length <= data.count else { throw Failure.damaged("bad JPEG segment length") }
            let segment = data.subdata(in: i..<(i + length))
            i += length
            if allowedJPEGMarker(marker) {
                if (0xC0...0xCF).contains(marker), ![0xC4, 0xC8, 0xCC].contains(marker) { keptFrame = true }
                out.append(contentsOf: [0xFF, marker])
                out.append(segment)
            }
            if marker == 0xDA { // SOS: copy entropy-coded data up to the next real marker (EOI).
                sawScan = true
                let start = i
                while i + 1 < data.count {
                    if data[i] == 0xFF, data[i + 1] != 0x00, !(0xD0...0xD7).contains(data[i + 1]) { break }
                    i += 1
                }
                out.append(data.subdata(in: start..<i))
            }
        }
        guard keptFrame, sawScan else { throw Failure.damaged("JPEG has no picture data") }
        throw Failure.damaged("JPEG has no end marker")
    }

    private static func allowedJPEGMarker(_ m: UInt8) -> Bool {
        if m == 0xDB || m == 0xC4 || m == 0xDD || m == 0xDA { return true } // DQT, DHT, DRI, SOS
        if (0xC0...0xCF).contains(m), ![0xC4, 0xC8, 0xCC].contains(m) { return true } // SOF
        return false
    }

    private static func verifyJPEG(_ data: Data) throws {
        guard data.count >= 4, data[0] == 0xFF, data[1] == 0xD8 else { throw Failure.stillHasHiddenData("bad JPEG start") }
        var i = 2
        var segments = 0
        while i < data.count {
            guard data[i] == 0xFF else { throw Failure.stillHasHiddenData("trailing JPEG bytes") }
            while i < data.count, data[i] == 0xFF { i += 1 }
            guard i < data.count else { throw Failure.stillHasHiddenData("trailing JPEG bytes") }
            let marker = data[i]; i += 1
            segments += 1
            if marker == 0xD9 {
                guard i == data.count else { throw Failure.stillHasHiddenData("trailing bytes after JPEG end") }
                guard segments >= 5 else { throw Failure.stillHasHiddenData("missing JPEG tables") }
                return
            }
            if marker == 0x01 || (0xD0...0xD7).contains(marker) { continue }
            guard i + 2 <= data.count else { throw Failure.stillHasHiddenData("short JPEG segment") }
            let length = Int(readU16(data, i))
            guard length >= 2, i + length <= data.count else { throw Failure.stillHasHiddenData("bad JPEG segment") }
            // Only the fixed JFIF header and decoding tables are allowed.
            let isJFIF = marker == 0xE0 && length == 16 && data.subdata(in: (i + 2)..<(i + 7)) == Data("JFIF\0".utf8)
            guard isJFIF || allowedJPEGMarker(marker) else {
                throw Failure.stillHasHiddenData(String(format: "JPEG segment 0x%02X", marker))
            }
            i += length
            if marker == 0xDA {
                while i + 1 < data.count {
                    if data[i] == 0xFF, data[i + 1] != 0x00, !(0xD0...0xD7).contains(data[i + 1]) { break }
                    i += 1
                }
            }
        }
        throw Failure.stillHasHiddenData("no JPEG end marker")
    }

    // MARK: - PNG

    /// Keeps only IHDR, IDAT and IEND: no eXIf, sRGB/iCCP, tEXt/iTXt/zTXt, tIME, pHYs or trailing bytes.
    private static func sanitizePNG(_ data: Data) throws -> Data {
        guard data.count >= 8, data.subdata(in: 0..<8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) else {
            throw Failure.damaged("not a PNG")
        }
        var out = data.subdata(in: 0..<8)
        var i = 8
        while i + 12 <= data.count {
            let length = Int(readU32(data, i))
            guard let type = String(bytes: data.subdata(in: (i + 4)..<(i + 8)), encoding: .isoLatin1),
                  length <= data.count - i - 12 else { throw Failure.damaged("bad PNG chunk") }
            let end = i + 12 + length
            switch type {
            case "IHDR": out.append(data.subdata(in: i..<end))
            case "IDAT": out.append(data.subdata(in: i..<end))
            case "IEND": out.append(data.subdata(in: i..<end)); try verifyPNG(out); return out
            default: break // drop every ancillary chunk
            }
            i = end
        }
        throw Failure.damaged("PNG has no end chunk")
    }

    private static func verifyPNG(_ data: Data) throws {
        let sig = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        guard data.count >= 8, data.subdata(in: 0..<8) == sig else { throw Failure.stillHasHiddenData("bad PNG start") }
        var i = 8
        var chunks = 0
        while i + 12 <= data.count {
            let length = Int(readU32(data, i))
            guard let type = String(bytes: data.subdata(in: (i + 4)..<(i + 8)), encoding: .isoLatin1),
                  length <= data.count - i - 12 else { throw Failure.stillHasHiddenData("bad PNG chunk") }
            guard ["IHDR", "IDAT", "IEND"].contains(type) else { throw Failure.stillHasHiddenData("PNG chunk \(type)") }
            chunks += 1
            i += 12 + length
            if type == "IEND" {
                guard i == data.count else { throw Failure.stillHasHiddenData("trailing bytes after PNG end") }
                guard chunks >= 3 else { throw Failure.stillHasHiddenData("PNG has no picture data") }
                return
            }
        }
        throw Failure.stillHasHiddenData("no PNG end chunk")
    }

    // MARK: - HEIC / ISO BMFF

    private struct Box {
        let type: String
        let start: Int
        let body: Int
        let end: Int
    }

    private static func boxes(_ data: Data, from start: Int, to end: Int) throws -> [Box] {
        var out: [Box] = []
        var i = start
        while i + 8 <= end {
            let size64 = UInt64(readU32(data, i))
            let header = size64 == 1 ? 16 : 8
            guard i + header <= end else { throw Failure.damaged("bad box header") }
            let size = size64 == 1 ? readU64(data, i + 8) : size64
            guard size >= UInt64(header), size <= UInt64(end - i) else { throw Failure.damaged("bad box size") }
            let type = String(bytes: data.subdata(in: (i + 4)..<(i + 8)), encoding: .isoLatin1) ?? "????"
            out.append(Box(type: type, start: i, body: i + header, end: i + Int(size)))
            i += Int(size)
        }
        guard i == end else { throw Failure.damaged("trailing box bytes") }
        return out
    }

    /// HEIC written by ImageIO contains an `Exif` item inside `mdat` even when no metadata was
    /// passed. Removes non-image items (EXIF, XMP, URIs, UUIDs), blanks their bytes in `mdat`
    /// in place so every offset stays valid, and drops any metadata boxes.
    private static func sanitizeHEIC(_ data: Data) throws -> Data {
        let top = try boxes(data, from: 0, to: data.count)
        guard top.contains(where: { $0.type == "ftyp" }), top.contains(where: { $0.type == "mdat" }),
              let meta = top.first(where: { $0.type == "meta" }) else { throw Failure.damaged("not a HEIC file") }
        var out = data
        var removedIDs = Set<UInt32>()
        var blankRanges: [(Int, Int)] = []

        let metaChildren = try boxes(data, from: meta.body + 4, to: meta.end)

        // Item IDs in `iloc` disambiguate `infe` layouts (ImageIO writes version 2 with 2-byte IDs).
        let ilocIDs = metaChildren.filter { $0.type == "iloc" }.reduce(Set<UInt32>()) { ids, box in
            (try? ids.union(ilocItemIDs(box, in: data))) ?? ids
        }

        for box in metaChildren where box.type == "iinf" {
            let version = data[box.body]
            let countSize = version == 0 ? 2 : 4
            let countPos = box.body + 4
            guard countPos + countSize <= box.end else { throw Failure.damaged("bad iinf") }
            let count = countSize == 4 ? Int(readU32(data, countPos)) : Int(readU16(data, countPos))
            var pos = countPos + countSize
            for _ in 0..<count {
                let entry = try boxes(data, from: pos, to: box.end).first
                guard let entry, entry.type == "infe" else { throw Failure.damaged("bad iinf entry") }
                pos = entry.end
                let (id, itemType) = try infeIDAndType(entry, in: data, ilocIDs: ilocIDs)
                if !allowedHEICItem(itemType) {
                    removedIDs.insert(id)
                    // The entry itself is dropped and its meta bytes zeroed by `rewriteHEICBoxes`.
                }
            }
        }
        guard !removedIDs.isEmpty else { try verifyHEIC(out); return out }

        // Blank the removed items' extents inside mdat (in place, so all offsets stay intact).
        for box in metaChildren where box.type == "iloc" {
            let v = data[box.body]
            let addr = Int(data[box.body + 4])
            let offsetSize = addr >> 4, lengthSize = addr & 0x0F
            let extra = Int(data[box.body + 5])
            let baseSize = extra >> 4, indexSize = v >= 1 ? extra & 0x0F : 0
            let countPos = box.body + 6
            let countSize = v >= 2 ? 4 : 2
            guard countPos + countSize <= box.end else { throw Failure.damaged("bad iloc") }
            let count = countSize == 4 ? Int(readU32(data, countPos)) : Int(readU16(data, countPos))
            var pos = countPos + countSize
            for _ in 0..<count {
                let idSize = v >= 2 ? 4 : 2
                guard pos + idSize + 2 + baseSize + 2 <= box.end else { throw Failure.damaged("bad iloc item") }
                let id = idSize == 4 ? readU32(data, pos) : UInt32(readU16(data, pos))
                pos += idSize
                if v >= 1 { pos += 2 } // construction method
                pos += 2 // data reference index
                let base = readInteger(data, pos, baseSize)
                pos += baseSize
                let extents = Int(readU16(data, pos))
                pos += 2
                for _ in 0..<extents {
                    guard pos + indexSize + offsetSize + lengthSize <= box.end else { throw Failure.damaged("bad iloc extent") }
                    pos += indexSize
                    let off = readInteger(data, pos, offsetSize)
                    pos += offsetSize
                    let len = readInteger(data, pos, lengthSize)
                    pos += lengthSize
                    if removedIDs.contains(id), len > 0 {
                        let start = base + off
                        guard start >= 0, len <= data.count - start else { throw Failure.damaged("bad iloc extent range") }
                        blankRanges.append((start, start + len))
                    }
                }
            }
        }
        // Blank from the end backwards so no index shifts while zeroing.
        for (start, end) in blankRanges.sorted(by: { $0.0 > $1.0 }) {
            guard start >= 0, end <= out.count, start <= end else { throw Failure.damaged("bad blank range") }
            out.replaceSubrange(start..<end, with: repeatElement(UInt8(0), count: end - start))
        }

        // Remove the entries for dropped items from iinf, iloc, iref, ipma, and any metadata boxes.
        out = try rewriteHEICBoxes(out, removedIDs: removedIDs)
        try verifyHEIC(out)
        return out
    }

    /// Reads (item_ID, item_type) from an `infe`, accepting both the ISO 4-byte ID layout and
    /// ImageIO's 2-byte ID layout by cross-checking against the IDs present in `iloc`.
    private static func infeIDAndType(_ entry: Box, in data: Data, ilocIDs: Set<UInt32>) throws -> (UInt32, String) {
        let body = entry.body
        guard body + 12 <= entry.end else { throw Failure.damaged("bad infe") }
        let v = data[body]
        let candidates: [(Int, Int)] = v >= 2 ? [(4, 10), (2, 8)] : [(2, 8)]
        for (idSize, typeAt) in candidates {
            guard body + typeAt + 4 <= entry.end else { continue }
            let id = idSize == 4 ? readU32(data, body + 4) : UInt32(readU16(data, body + 4))
            let type = String(bytes: data.subdata(in: (body + typeAt)..<(body + typeAt + 4)), encoding: .isoLatin1) ?? ""
            if ilocIDs.isEmpty || ilocIDs.contains(id) { return (id, type) }
        }
        let id = UInt32(readU16(data, body + 4))
        let type = String(bytes: data.subdata(in: (body + 8)..<(body + 12)), encoding: .isoLatin1) ?? ""
        return (id, type)
    }

    /// Walks all items and extents of an `iloc` box and returns their item IDs.
    private static func ilocItemIDs(_ box: Box, in data: Data) throws -> Set<UInt32> {
        let v = data[box.body]
        let addr = Int(data[box.body + 4])
        let offsetSize = addr >> 4, lengthSize = addr & 0x0F
        let extra = Int(data[box.body + 5])
        let baseSize = extra >> 4, indexSize = v >= 1 ? extra & 0x0F : 0
        let countSize = v >= 2 ? 4 : 2
        let idSize = v >= 2 ? 4 : 2
        guard box.body + 6 + countSize <= box.end else { throw Failure.damaged("bad iloc") }
        let count = countSize == 4 ? Int(readU32(data, box.body + 6)) : Int(readU16(data, box.body + 6))
        var pos = box.body + 6 + countSize
        var ids = Set<UInt32>()
        for _ in 0..<count {
            guard pos + idSize + 2 + baseSize + 2 <= box.end else { throw Failure.damaged("bad iloc item") }
            let id = idSize == 4 ? readU32(data, pos) : UInt32(readU16(data, pos))
            ids.insert(id)
            pos += idSize + (v >= 1 ? 2 : 0) + 2 + baseSize
            let extents = Int(readU16(data, pos)); pos += 2
            for _ in 0..<extents {
                guard pos + indexSize + offsetSize + lengthSize <= box.end else { throw Failure.damaged("bad iloc extent") }
                pos += indexSize + offsetSize + lengthSize
            }
        }
        return ids
    }

    private static func allowedHEICItem(_ type: String) -> Bool {
        ["hvc1", "hev1", "hvt1", "jpeg", "png", "grid", "iovs", "iden", "prem", "altr", "av01"].contains(type)
    }

    /// Rebuilds the small `meta` boxes that list items, compactly, and pads `meta` to its exact
    /// original byte length with one zeroed `free` box. Keeping `meta`'s size unchanged keeps every
    /// `iloc` offset into `mdat` valid.
    private static func rewriteHEICBoxes(_ data: Data, removedIDs: Set<UInt32>) throws -> Data {
        let top = try boxes(data, from: 0, to: data.count)
        guard let meta = top.first(where: { $0.type == "meta" }) else { throw Failure.damaged("lost meta box") }
        let children = try boxes(data, from: meta.body + 4, to: meta.end)
        func childData(_ box: Box) -> Data { data.subdata(in: box.start..<box.end) }
        func withSize(_ box: Box, _ payload: Data) throws -> Data {
            let size = 8 + payload.count
            guard size <= UInt32.max else { throw Failure.damaged("HEIC box too large") }
            return withBytes(UInt32(size)) + Data(box.type.utf8) + payload
        }

        var rebuilt: [Data] = []
        for box in children {
            switch box.type {
            case "iinf":
                let version = data[box.body]
                let countSize = version == 0 ? 2 : 4
                var payload = data.subdata(in: box.body..<(box.body + 4 + countSize))
                var pos = box.body + 4 + countSize
                var n = 0
                while pos < box.end {
                    let entry = try boxes(data, from: pos, to: box.end).first
                    guard let entry, entry.type == "infe" else { throw Failure.damaged("bad infe") }
                    pos = entry.end
                    let (id, _) = try infeIDAndType(entry, in: data, ilocIDs: [])
                    if !removedIDs.contains(id) { payload.append(childData(entry)); n += 1 }
                }
                let countAt = 4
                if countSize == 2 { payload.replaceSubrange(countAt..<(countAt + 2), with: withBytes(UInt16(n))) }
                else { payload.replaceSubrange(countAt..<(countAt + 4), with: withBytes(UInt32(n))) }
                rebuilt.append(try withSize(box, payload))
            case "iloc":
                let v = data[box.body]
                let addr = Int(data[box.body + 4])
                let offsetSize = addr >> 4, lengthSize = addr & 0x0F
                let extra = Int(data[box.body + 5])
                let baseSize = extra >> 4, indexSize = v >= 1 ? extra & 0x0F : 0
                let countSize = v >= 2 ? 4 : 2
                let countPos = 6
                let count = countSize == 4 ? Int(readU32(data, box.body + countPos)) : Int(readU16(data, box.body + countPos))
                var payload = data.subdata(in: box.body..<(box.body + countPos + countSize))
                var pos = box.body + countPos + countSize
                var n = 0
                for _ in 0..<count {
                    let idSize = v >= 2 ? 4 : 2
                    let itemStart = pos
                    guard pos + idSize + 2 + baseSize + 2 <= box.end else { throw Failure.damaged("bad iloc item") }
                    let id = idSize == 4 ? readU32(data, pos) : UInt32(readU16(data, pos))
                    pos += idSize + (v >= 1 ? 2 : 0) + 2 + baseSize
                    let extents = Int(readU16(data, pos)); pos += 2
                    for _ in 0..<extents {
                        guard pos + indexSize + offsetSize + lengthSize <= box.end else { throw Failure.damaged("bad iloc extent") }
                        pos += indexSize + offsetSize + lengthSize
                    }
                    if !removedIDs.contains(id) { payload.append(data.subdata(in: itemStart..<pos)); n += 1 }
                }
                let countAt = countPos
                if countSize == 4 { payload.replaceSubrange(countAt..<(countAt + 4), with: withBytes(UInt32(n))) }
                else { payload.replaceSubrange(countAt..<(countAt + 2), with: withBytes(UInt16(n))) }
                rebuilt.append(try withSize(box, payload))
            case "iref":
                let v = data[box.body]
                let idSize = v >= 1 ? 4 : 2
                var payload = data.subdata(in: box.body..<(box.body + 4))
                var pos = box.body + 4
                while pos + 8 <= box.end {
                    guard let ref = try boxes(data, from: pos, to: box.end).first else { throw Failure.damaged("bad iref") }
                    pos = ref.end
                    let from = idSize == 4 ? readU32(data, ref.body) : UInt32(readU16(data, ref.body))
                    var p = ref.body + idSize
                    guard p + 2 <= ref.end else { throw Failure.damaged("bad iref") }
                    let count = Int(readU16(data, p)); p += 2
                    guard p + count * idSize <= ref.end else { throw Failure.damaged("bad iref") }
                    let tos = (0..<count).map { i -> UInt32 in
                        let q = p + i * idSize
                        return idSize == 4 ? readU32(data, q) : UInt32(readU16(data, q))
                    }
                    if !removedIDs.contains(from), !tos.contains(where: { removedIDs.contains($0) }) {
                        payload.append(childData(ref))
                    }
                }
                rebuilt.append(try withSize(box, payload))
            case "iprp":
                let iprpChildren = try boxes(data, from: box.body, to: box.end)
                var iprpPayload = Data()
                for sub in iprpChildren {
                    guard sub.type == "ipma" else { iprpPayload.append(childData(sub)); continue }
                    let v = data[sub.body]
                    let countSize = 4
                    let idSize = v >= 1 ? 4 : 2
                    var ipmaPayload = data.subdata(in: sub.body..<(sub.body + 4 + countSize))
                    var pos = sub.body + 4 + countSize
                    let count = Int(readU32(data, sub.body + 4))
                    var n = 0
                    for _ in 0..<count {
                        let entryStart = pos
                        guard pos + idSize + 1 <= sub.end else { throw Failure.damaged("bad ipma") }
                        let id = idSize == 4 ? readU32(data, pos) : UInt32(readU16(data, pos))
                        pos += idSize
                        let assoc = Int(data[pos]); pos += 1
                        pos += Int(assoc & 0x7F) * (v >= 1 ? 2 : 1)
                        guard pos <= sub.end else { throw Failure.damaged("bad ipma entry") }
                        if !removedIDs.contains(id) { ipmaPayload.append(data.subdata(in: entryStart..<pos)); n += 1 }
                    }
                    ipmaPayload.replaceSubrange(4..<8, with: withBytes(UInt32(n)))
                    iprpPayload.append(try withSize(sub, ipmaPayload))
                }
                rebuilt.append(try withSize(box, iprpPayload))
            case "udta", "uuid", "XMP ":
                break // dropped; its bytes become part of the zeroed `free` padding
            default:
                rebuilt.append(childData(box))
            }
        }
        var body = rebuilt.reduce(Data()) { $0 + $1 }
        let capacity = meta.end - (meta.body + 4)
        guard body.count <= capacity else { throw Failure.damaged("meta overflow") }
        let pad = capacity - body.count
        if pad > 0 {
            guard pad >= 8 else { throw Failure.damaged("meta padding too small") }
            body.append(withBytes(UInt32(pad)))
            body.append(Data("free".utf8))
            body.append(contentsOf: repeatElement(UInt8(0), count: pad - 8))
        }
        var out = data
        out.replaceSubrange((meta.body + 4)..<meta.end, with: body)
        return out
    }

    private static func verifyHEIC(_ data: Data) throws {
        let top = try boxes(data, from: 0, to: data.count)
        let forbiddenTop = Set(["udta", "uuid", "XMP ", "meta2"])
        for box in top where forbiddenTop.contains(box.type) {
            throw Failure.stillHasHiddenData("HEIC box \(box.type)")
        }
        guard let meta = top.first(where: { $0.type == "meta" }) else { throw Failure.stillHasHiddenData("no HEIC meta box") }
        let children = try boxes(data, from: meta.body + 4, to: meta.end)
        for box in children where forbiddenTop.contains(box.type) {
            throw Failure.stillHasHiddenData("HEIC meta box \(box.type)")
        }
        var itemIDs = Set<UInt32>()
        if let iinf = children.first(where: { $0.type == "iinf" }) {
            let v = data[iinf.body]
            let countSize = v == 0 ? 2 : 4
            let countPos = iinf.body + 4
            let count = countSize == 4 ? Int(readU32(data, countPos)) : Int(readU16(data, countPos))
            var pos = countPos + countSize
            for _ in 0..<count {
                let entry = try boxes(data, from: pos, to: iinf.end).first
                guard let entry, entry.type == "infe" else { throw Failure.stillHasHiddenData("bad HEIC item list") }
                pos = entry.end
                let (id, itemType) = try infeIDAndType(entry, in: data, ilocIDs: [])
                guard allowedHEICItem(itemType) else { throw Failure.stillHasHiddenData("HEIC item \(itemType)") }
                itemIDs.insert(id)
            }
        }
        // No orphan locations, references or property links to removed items.
        for iloc in children where iloc.type == "iloc" {
            let ids = try ilocItemIDs(iloc, in: data)
            for id in ids where !itemIDs.contains(id) {
                throw Failure.stillHasHiddenData("orphan HEIC item \(id)")
            }
        }
        if let iref = children.first(where: { $0.type == "iref" }) {
            let v = data[iref.body]
            let idSize = v >= 1 ? 4 : 2
            var pos = iref.body + 4
            while pos + 8 <= iref.end {
                guard let ref = try boxes(data, from: pos, to: iref.end).first else { throw Failure.stillHasHiddenData("bad iref") }
                pos = ref.end
                let from = idSize == 4 ? readU32(data, ref.body) : UInt32(readU16(data, ref.body))
                var p = ref.body + idSize
                guard p + 2 <= ref.end else { throw Failure.stillHasHiddenData("bad iref") }
                let count = Int(readU16(data, p)); p += 2
                guard p + count * idSize <= ref.end else { throw Failure.stillHasHiddenData("bad iref") }
                guard itemIDs.contains(from) else { throw Failure.stillHasHiddenData("orphan HEIC reference") }
                for k in 0..<count {
                    let q = p + k * idSize
                    let to = idSize == 4 ? readU32(data, q) : UInt32(readU16(data, q))
                    guard itemIDs.contains(to) else { throw Failure.stillHasHiddenData("orphan HEIC reference") }
                }
            }
        }
        if let iprp = children.first(where: { $0.type == "iprp" }),
           let ipma = try boxes(data, from: iprp.body, to: iprp.end).first(where: { $0.type == "ipma" }) {
            let v = data[ipma.body]
            let countSize = 4
            let idSize = v >= 1 ? 4 : 2
            let count = Int(readU32(data, ipma.body + 4))
            var pos = ipma.body + 4 + countSize
            for _ in 0..<count {
                guard pos + idSize + 1 <= ipma.end else { throw Failure.stillHasHiddenData("bad ipma") }
                let id = idSize == 4 ? readU32(data, pos) : UInt32(readU16(data, pos))
                guard itemIDs.contains(id) else { throw Failure.stillHasHiddenData("orphan HEIC property link") }
                pos += idSize
                let assoc = Int(data[pos]); pos += 1
                pos += Int(assoc & 0x7F) * (v >= 1 ? 2 : 1)
            }
        }
        // Removed item extents inside `mdat` must be zeroed, not merely unreferenced.
        for box in top where box.type == "mdat" {
            let media = data.subdata(in: box.body..<box.end)
            for marker in ["Exif\0\0", "http://ns.adobe.com", "<x:xmpmeta", "c2pa", "JUMBF", "SynthID", "uuid"] {
                if media.range(of: Data(marker.utf8)) != nil { throw Failure.stillHasHiddenData("HEIC media marker") }
            }
        }
    }

    // MARK: - MP4 / MOV

    /// AVFoundation already re-encodes every frame and sound sample. This removes encoder-added
    /// metadata boxes (udta, meta, uuid, free-form © atoms) by zeroing them in place so every media
    /// offset stays valid, clears the creation/modification times and handler names written by the
    /// encoder, and truncates anything trailing the last box.
    private static func sanitizeMP4(_ data: Data) throws -> Data {
        // Ignore any bytes after the last complete top-level box: a muxer may have appended data
        // that is not part of the movie. The strict parser in `verifyMP4` rejects such bytes.
        var lastEnd = 0
        var i = 0
        while i + 8 <= data.count {
            let size32 = readU32(data, i)
            let header = size32 == 1 ? 16 : 8
            guard i + header <= data.count else { break }
            let size = size32 == 1 ? readU64(data, i + 8) : UInt64(size32)
            let boxEnd: Int
            if size == 0 { boxEnd = data.count }
            else {
                guard size >= UInt64(header), size <= UInt64(data.count - i) else { break }
                boxEnd = i + Int(size)
            }
            lastEnd = boxEnd
            i = boxEnd
        }
        guard lastEnd > 0 else { throw Failure.damaged("not an MP4 file") }
        var out = data.subdata(in: 0..<lastEnd)
        let top = try boxes(out, from: 0, to: out.count)
        guard top.contains(where: { $0.type == "ftyp" }), top.contains(where: { $0.type == "mdat" }) else {
            throw Failure.damaged("not an MP4 file")
        }
        let metadataBoxes = Set(["udta", "meta", "uuid", "ilst", "©nam", "©xyz", "©day", "©too", "©cmt", "©ART"])
        func walk(_ list: [Box]) throws {
            for box in list {
                if metadataBoxes.contains(box.type) {
                    // Keep the size field but zero the type and body: no hidden string survives,
                    // and every later box offset stays valid because the byte length is unchanged.
                    out.replaceSubrange((box.start + 4)..<box.end, with: Data(repeating: 0, count: box.end - box.start - 4))
                } else if ["mvhd", "tkhd", "mdhd"].contains(box.type) {
                    // Encoder wall-clock times are metadata too; zero both fields in place.
                    let times = try mp4TimeRange(box, in: out)
                    out.replaceSubrange(times, with: Data(repeating: 0, count: times.count))
                } else if box.type == "hdlr" {
                    let name = try handlerNameRange(box, in: out)
                    if !name.isEmpty { out.replaceSubrange(name, with: Data(repeating: 0, count: name.count)) }
                } else if ["moov", "trak", "mdia", "minf", "stbl", "edts", "dinf", "mvex"].contains(box.type) {
                    try walk(try boxes(out, from: box.body, to: box.end))
                }
            }
        }
        try walk(top)
        try verifyMP4(out)
        return out
    }

    /// The two adjacent creation/modification fields of a movie, track or media header.
    private static func mp4TimeRange(_ box: Box, in data: Data) throws -> Range<Int> {
        guard box.end >= box.body + 4 else { throw Failure.damaged("short MP4 header") }
        let field = data[box.body] == 1 ? 8 : 4
        let start = box.body + 4
        guard start + field * 2 <= box.end else { throw Failure.damaged("short MP4 times") }
        return start..<(start + field * 2)
    }

    /// The optional name after a handler box's fixed 24-byte body.
    private static func handlerNameRange(_ box: Box, in data: Data) throws -> Range<Int> {
        let start = box.body + 24
        guard start <= box.end else { throw Failure.damaged("short MP4 handler") }
        return start..<box.end
    }

    private static func verifyMP4(_ data: Data) throws {
        let top = try boxes(data, from: 0, to: data.count)
        let forbidden = Set(["udta", "meta", "uuid", "ilst", "©nam", "©xyz", "©day", "©too", "©cmt", "©ART"])
        func walk(_ list: [Box]) throws {
            for box in list {
                if forbidden.contains(box.type) { throw Failure.stillHasHiddenData("video box \(box.type)") }
                if ["mvhd", "tkhd", "mdhd"].contains(box.type) {
                    let times = try mp4TimeRange(box, in: data)
                    if times.contains(where: { data[$0] != 0 }) {
                        throw Failure.stillHasHiddenData("video timestamp \(box.type)")
                    }
                }
                if box.type == "hdlr" {
                    let name = try handlerNameRange(box, in: data)
                    if name.contains(where: { data[$0] != 0 }) {
                        throw Failure.stillHasHiddenData("video handler name")
                    }
                }
            }
            for box in list where ["moov", "trak", "mdia", "minf", "stbl", "edts", "dinf", "mvex"].contains(box.type) {
                try walk(try boxes(data, from: box.body, to: box.end))
            }
        }
        try walk(top)
    }

    // MARK: - numbers

    private static func readU16(_ d: Data, _ i: Int) -> UInt16 {
        (UInt16(d[i]) << 8) | UInt16(d[i + 1])
    }

    private static func readU32(_ d: Data, _ i: Int) -> UInt32 {
        (UInt32(d[i]) << 24) | (UInt32(d[i + 1]) << 16) | (UInt32(d[i + 2]) << 8) | UInt32(d[i + 3])
    }

    private static func readU64(_ d: Data, _ i: Int) -> UInt64 {
        (UInt64(readU32(d, i)) << 32) | UInt64(readU32(d, i + 4))
    }

    private static func readInteger(_ d: Data, _ i: Int, _ size: Int) -> Int {
        var value = 0
        for k in 0..<size { value = (value << 8) | Int(d[i + k]) }
        return value
    }

    private static func withBytes(_ v: UInt16) -> Data { Data([UInt8(v >> 8), UInt8(v & 0xFF)]) }
    private static func withBytes(_ v: UInt32) -> Data {
        Data([UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
    }
    private static func withBytes(_ v: UInt64) -> Data {
        withBytes(UInt32(v >> 32)) + withBytes(UInt32(v & 0xFFFF_FFFF))
    }
}
