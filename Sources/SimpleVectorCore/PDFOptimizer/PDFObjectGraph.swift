import Foundation
import zlib

// MARK: - PDF Value AST

public indirect enum PDFValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case real(Double)
    case name(String)
    case string(Data)
    case hexString(Data)
    case array([PDFValue])
    case dict([String: PDFValue])
    case ref(Int, Int)
    case stream(dict: [String: PDFValue], data: Data)

    public var intValue: Int? {
        switch self {
        case .int(let v): return Int(v)
        case .real(let v): return Int(v)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .int(let v): return Double(v)
        case .real(let v): return v
        default: return nil
        }
    }

    public var nameValue: String? {
        if case .name(let s) = self { return s }
        return nil
    }

    public var arrayValue: [PDFValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var dictValue: [String: PDFValue]? {
        switch self {
        case .dict(let d): return d
        case .stream(let d, _): return d
        default: return nil
        }
    }

    public var refObjectNumber: Int? {
        if case .ref(let n, _) = self { return n }
        return nil
    }

    /// Recursively collects all indirect object numbers referenced inside this value.
    public func collectReferences(into set: inout Set<Int>) {
        switch self {
        case .ref(let num, _):
            set.insert(num)
        case .array(let items):
            for item in items { item.collectReferences(into: &set) }
        case .dict(let dict):
            for (_, v) in dict { v.collectReferences(into: &set) }
        case .stream(let dict, _):
            for (_, v) in dict { v.collectReferences(into: &set) }
        default:
            break
        }
    }

    /// Recursively rewrites indirect object references using a mapping dictionary.
    public func remappingReferences(_ map: [Int: Int]) -> PDFValue {
        switch self {
        case .ref(let num, _):
            if let mapped = map[num] {
                return .ref(mapped, 0)
            }
            return .null
        case .array(let items):
            return .array(items.map { $0.remappingReferences(map) })
        case .dict(let dict):
            var out: [String: PDFValue] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                out[k] = v.remappingReferences(map)
            }
            return .dict(out)
        case .stream(let dict, let data):
            var out: [String: PDFValue] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                out[k] = v.remappingReferences(map)
            }
            return .stream(dict: out, data: data)
        default:
            return self
        }
    }
}

// MARK: - Stream Codecs (zlib Level 9, PNG Predictors, ASCIIHex, ASCII85)

public enum PDFStreamCodec {
    public static func flateCompress(_ data: Data, level: Int32 = Z_BEST_COMPRESSION) -> Data? {
        if data.isEmpty {
            // Valid empty zlib stream
            return flateCompressNonEmpty(Data(), level: level)
        }
        return flateCompressNonEmpty(data, level: level)
    }

    private static func flateCompressNonEmpty(_ data: Data, level: Int32) -> Data? {
        var stream = z_stream()
        let initStatus = deflateInit_(
            &stream,
            level,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else { return nil }
        defer { deflateEnd(&stream) }

        let bound = deflateBound(&stream, uLong(data.count))
        var out = Data(count: Int(bound) + 64)

        let status: Int32 = data.withUnsafeBytes { srcBuf in
            out.withUnsafeMutableBytes { dstBuf in
                stream.next_in = UnsafeMutablePointer<Bytef>(mutating: srcBuf.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(data.count)
                stream.next_out = dstBuf.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(dstBuf.count)
                return deflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END else { return nil }
        out.count = Int(stream.total_out)
        return out
    }

    public static func flateDecompress(_ data: Data, maxOutputBytes: Int = 256 * 1024 * 1024) -> Data? {
        if let res = inflateInternal(data, windowBits: MAX_WBITS, maxOutputBytes: maxOutputBytes) {
            return res
        }
        // Fallback: raw deflate stream (occasionally produced by quirky PDF generators)
        return inflateInternal(data, windowBits: -MAX_WBITS, maxOutputBytes: maxOutputBytes)
    }

    private static func inflateInternal(_ data: Data, windowBits: Int32, maxOutputBytes: Int) -> Data? {
        guard !data.isEmpty else { return Data() }
        var stream = z_stream()
        let initStatus = inflateInit2_(
            &stream,
            windowBits,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else { return nil }
        defer { inflateEnd(&stream) }

        let chunkSize = max(16_384, min(data.count * 4, 2 * 1024 * 1024))
        var out = Data()
        out.reserveCapacity(chunkSize)
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        let success: Bool = data.withUnsafeBytes { srcBuf in
            guard let base = srcBuf.bindMemory(to: Bytef.self).baseAddress else { return false }
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: base)
            stream.avail_in = uInt(data.count)

            while true {
                let status: Int32 = buffer.withUnsafeMutableBytes { dstBuf in
                    stream.next_out = dstBuf.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(chunkSize)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    if out.count + produced > maxOutputBytes { return false }
                    out.append(buffer, count: produced)
                }
                if status == Z_STREAM_END {
                    return true
                }
                if status == Z_BUF_ERROR && stream.avail_in == 0 && !out.isEmpty {
                    // Truncated zlib trailer, tolerate partial valid output
                    return true
                }
                if status != Z_OK {
                    return false
                }
                if produced == 0 && stream.avail_in == 0 {
                    return !out.isEmpty
                }
            }
        }
        return success ? out : nil
    }

    /// Decodes PNG predictors (Predictor 10..15) or TIFF Predictor 2.
    public static func undoPredictor(
        _ data: Data,
        predictor: Int,
        columns: Int,
        colors: Int = 1,
        bitsPerComponent: Int = 8
    ) -> Data? {
        guard predictor > 1 else { return data }
        let bpp = max(1, (colors * bitsPerComponent + 7) / 8)
        let rowBytes = max(1, (columns * colors * bitsPerComponent + 7) / 8)

        if predictor >= 10 && predictor <= 15 {
            let stride = rowBytes + 1
            guard data.count >= stride else { return nil }
            let rowCount = data.count / stride
            var out = Data(count: rowCount * rowBytes)
            data.withUnsafeBytes { srcRaw in
                out.withUnsafeMutableBytes { dstRaw in
                    let src = srcRaw.bindMemory(to: UInt8.self)
                    let dst = dstRaw.bindMemory(to: UInt8.self)
                    for row in 0..<rowCount {
                        let sOff = row * stride
                        let dOff = row * rowBytes
                        let filterType = src[sOff]
                        for i in 0..<rowBytes {
                            let raw = src[sOff + 1 + i]
                            let left: UInt8 = i >= bpp ? dst[dOff + i - bpp] : 0
                            let up: UInt8 = row > 0 ? dst[dOff - rowBytes + i] : 0
                            let upLeft: UInt8 = (row > 0 && i >= bpp) ? dst[dOff - rowBytes + i - bpp] : 0
                            let recon: UInt8
                            switch filterType {
                            case 0: recon = raw
                            case 1: recon = raw &+ left
                            case 2: recon = raw &+ up
                            case 3: recon = raw &+ UInt8((Int(left) + Int(up)) >> 1)
                            case 4: recon = raw &+ paeth(left, up, upLeft)
                            default: recon = raw
                            }
                            dst[dOff + i] = recon
                        }
                    }
                }
            }
            return out
        } else if predictor == 2 && bitsPerComponent == 8 {
            let rowCount = data.count / rowBytes
            var out = data
            out.withUnsafeMutableBytes { dstRaw in
                let dst = dstRaw.bindMemory(to: UInt8.self)
                for row in 0..<rowCount {
                    let dOff = row * rowBytes
                    for i in bpp..<rowBytes {
                        dst[dOff + i] = dst[dOff + i] &+ dst[dOff + i - bpp]
                    }
                }
            }
            return out
        }
        return nil
    }

    /// Encodes scanlines with optimal PNG Predictor 15 (minimum sum of absolute residuals per row).
    public static func applyPNGPredictor15(
        _ data: Data,
        columns: Int,
        colors: Int = 1,
        bitsPerComponent: Int = 8
    ) -> Data {
        let bpp = max(1, (colors * bitsPerComponent + 7) / 8)
        let rowBytes = max(1, (columns * colors * bitsPerComponent + 7) / 8)
        let rowCount = data.count / rowBytes
        guard rowCount > 0 else { return data }

        var out = Data(count: rowCount * (rowBytes + 1))
        var candidates = Array(repeating: [UInt8](repeating: 0, count: rowBytes), count: 5)

        data.withUnsafeBytes { srcRaw in
            out.withUnsafeMutableBytes { dstRaw in
                let src = srcRaw.bindMemory(to: UInt8.self)
                let dst = dstRaw.bindMemory(to: UInt8.self)
                for row in 0..<rowCount {
                    let sOff = row * rowBytes
                    var bestFilter: UInt8 = 0
                    var bestScore = Int.max

                    for f: UInt8 in 0...4 {
                        var score = 0
                        for i in 0..<rowBytes {
                            let cur = src[sOff + i]
                            let left: UInt8 = i >= bpp ? src[sOff + i - bpp] : 0
                            let up: UInt8 = row > 0 ? src[sOff - rowBytes + i] : 0
                            let upLeft: UInt8 = (row > 0 && i >= bpp) ? src[sOff - rowBytes + i - bpp] : 0
                            let diff: UInt8
                            switch f {
                            case 0: diff = cur
                            case 1: diff = cur &- left
                            case 2: diff = cur &- up
                            case 3: diff = cur &- UInt8((Int(left) + Int(up)) >> 1)
                            default: diff = cur &- paeth(left, up, upLeft)
                            }
                            candidates[Int(f)][i] = diff
                            let signed = Int(Int8(bitPattern: diff))
                            score += abs(signed)
                        }
                        if score < bestScore {
                            bestScore = score
                            bestFilter = f
                        }
                    }

                    let dOff = row * (rowBytes + 1)
                    dst[dOff] = bestFilter
                    let chosen = candidates[Int(bestFilter)]
                    for i in 0..<rowBytes {
                        dst[dOff + 1 + i] = chosen[i]
                    }
                }
            }
        }
        return out
    }

    @inline(__always)
    private static func paeth(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> UInt8 {
        let ia = Int(a), ib = Int(b), ic = Int(c)
        let p = ia + ib - ic
        let pa = abs(p - ia)
        let pb = abs(p - ib)
        let pc = abs(p - ic)
        if pa <= pb && pa <= pc { return a }
        if pb <= pc { return b }
        return c
    }

    public static func decodeASCIIHex(_ data: Data) -> Data? {
        var out = Data()
        out.reserveCapacity(data.count / 2)
        var highNibble: UInt8? = nil
        for byte in data {
            if byte == 0x3E { break } // '>'
            if let v = hexDigitValue(byte) {
                if let hi = highNibble {
                    out.append((hi << 4) | v)
                    highNibble = nil
                } else {
                    highNibble = v
                }
            }
        }
        if let hi = highNibble {
            out.append(hi << 4)
        }
        return out
    }

    public static func decodeASCII85(_ data: Data) -> Data? {
        var out = Data()
        out.reserveCapacity(data.count * 4 / 5)
        var group: [UInt32] = []
        group.reserveCapacity(5)
        var i = 0
        let bytes = [UInt8](data)
        while i < bytes.count {
            let b = bytes[i]
            i += 1
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0C || b == 0x00 {
                continue
            }
            if b == 0x7E { // '~'
                break
            }
            if b == 0x7A && group.isEmpty { // 'z' -> four zero bytes
                out.append(contentsOf: [0, 0, 0, 0])
                continue
            }
            guard b >= 0x21 && b <= 0x75 else { return nil }
            group.append(UInt32(b - 0x21))
            if group.count == 5 {
                let val = (((group[0] * 85 + group[1]) * 85 + group[2]) * 85 + group[3]) * 85 + group[4]
                out.append(UInt8((val >> 24) & 0xFF))
                out.append(UInt8((val >> 16) & 0xFF))
                out.append(UInt8((val >> 8) & 0xFF))
                out.append(UInt8(val & 0xFF))
                group.removeAll(keepingCapacity: true)
            }
        }
        if !group.isEmpty {
            let count = group.count
            guard count >= 2 else { return nil }
            while group.count < 5 { group.append(84) }
            let val = (((group[0] * 85 + group[1]) * 85 + group[2]) * 85 + group[3]) * 85 + group[4]
            let decoded: [UInt8] = [
                UInt8((val >> 24) & 0xFF),
                UInt8((val >> 16) & 0xFF),
                UInt8((val >> 8) & 0xFF),
                UInt8(val & 0xFF),
            ]
            out.append(contentsOf: decoded.prefix(count - 1))
        }
        return out
    }

    @inline(__always)
    static func hexDigitValue(_ b: UInt8) -> UInt8? {
        switch b {
        case 0x30...0x39: return b - 0x30
        case 0x41...0x46: return b - 0x41 + 10
        case 0x61...0x66: return b - 0x61 + 10
        default: return nil
        }
    }
}

// MARK: - PDF Object Graph (Parser & Serializer)

public final class PDFObjectGraph: @unchecked Sendable {
    public var objects: [Int: PDFValue]
    public var trailer: [String: PDFValue]
    public var pdfVersion: String
    public let originalByteCount: Int

    public init(objects: [Int: PDFValue], trailer: [String: PDFValue], pdfVersion: String = "1.7", originalByteCount: Int = 0) {
        self.objects = objects
        self.trailer = trailer
        self.pdfVersion = pdfVersion
        self.originalByteCount = originalByteCount
    }

    public var nextObjectNumber: Int {
        (objects.keys.max() ?? 0) + 1
    }

    public func allocateObject(_ value: PDFValue) -> Int {
        let num = nextObjectNumber
        objects[num] = value
        return num
    }

    public func resolve(_ value: PDFValue?) -> PDFValue? {
        guard let value else { return nil }
        var cur = value
        var depth = 0
        while case .ref(let num, _) = cur, depth < 12 {
            guard let next = objects[num] else { return nil }
            cur = next
            depth += 1
        }
        return cur
    }

    public func resolveDict(_ value: PDFValue?) -> [String: PDFValue]? {
        resolve(value)?.dictValue
    }

    public func resolveInt(_ value: PDFValue?) -> Int? {
        resolve(value)?.intValue
    }

    /// Decodes a stream's raw payload if its filters are standard lossless codecs (Flate, ASCIIHex, ASCII85).
    public func decodeStreamData(dict: [String: PDFValue], rawData: Data) -> Data? {
        let filters = extractFilterNames(from: dict)
        if filters.isEmpty { return rawData }

        let decodeParmsArray = extractDecodeParms(from: dict, filterCount: filters.count)
        var current = rawData
        for (idx, filter) in filters.enumerated() {
            let parms = idx < decodeParmsArray.count ? decodeParmsArray[idx] : nil
            switch filter {
            case "FlateDecode", "Fl":
                guard var inflated = PDFStreamCodec.flateDecompress(current) else { return nil }
                if let parms, let pred = resolveInt(parms["Predictor"]), pred > 1 {
                    let cols = resolveInt(parms["Columns"]) ?? 1
                    let colors = resolveInt(parms["Colors"]) ?? 1
                    let bpc = resolveInt(parms["BitsPerComponent"]) ?? 8
                    guard let unpredicted = PDFStreamCodec.undoPredictor(
                        inflated, predictor: pred, columns: cols, colors: colors, bitsPerComponent: bpc
                    ) else { return nil }
                    inflated = unpredicted
                }
                current = inflated
            case "ASCIIHexDecode", "AHx":
                guard let decoded = PDFStreamCodec.decodeASCIIHex(current) else { return nil }
                current = decoded
            case "ASCII85Decode", "A85":
                guard let decoded = PDFStreamCodec.decodeASCII85(current) else { return nil }
                current = decoded
            default:
                return nil
            }
        }
        return current
    }

    public func extractFilterNames(from dict: [String: PDFValue]) -> [String] {
        guard let f = resolve(dict["Filter"]) else { return [] }
        switch f {
        case .name(let n): return [n]
        case .array(let arr): return arr.compactMap { resolve($0)?.nameValue }
        default: return []
        }
    }

    private func extractDecodeParms(from dict: [String: PDFValue], filterCount: Int) -> [[String: PDFValue]?] {
        guard let dp = resolve(dict["DecodeParms"]) else {
            return Array(repeating: nil, count: filterCount)
        }
        switch dp {
        case .dict(let d):
            return [d]
        case .array(let arr):
            return arr.map { resolve($0)?.dictValue }
        default:
            return Array(repeating: nil, count: filterCount)
        }
    }

    // MARK: - Parsing

    public static func parse(data: Data) throws -> PDFObjectGraph {
        guard data.count >= 16 else { throw PDFOptimizerError.invalidPDF }
        let bytes = [UInt8](data)

        // Extract PDF version header
        var version = "1.7"
        if let headerRange = findSubsequence([UInt8]("%PDF-".utf8), in: bytes, range: 0..<min(1024, bytes.count)) {
            let vStart = headerRange.upperBound
            let vEnd = min(bytes.count, vStart + 3)
            if vEnd > vStart, let s = String(bytes: bytes[vStart..<vEnd], encoding: .ascii) {
                version = s
            }
        } else {
            throw PDFOptimizerError.invalidPDF
        }

        // Parse XRef table(s) / XRef stream(s)
        let parser = PDFRawParser(bytes: bytes)
        let (xrefEntries, trailerDict) = try parser.parseXRefChain()

        if trailerDict["Encrypt"] != nil && trailerDict["Encrypt"] != .null {
            throw PDFOptimizerError.encryptedPDF
        }
        guard trailerDict["Root"] != nil else {
            throw PDFOptimizerError.invalidPDF
        }

        var objects: [Int: PDFValue] = [:]
        objects.reserveCapacity(xrefEntries.count)

        // First pass: parse all type-1 (uncompressed) objects
        var objStmGroups: [Int: [(objNum: Int, index: Int)]] = [:]
        for (objNum, entry) in xrefEntries {
            switch entry {
            case .inUse(let offset, _):
                if let parsed = parser.parseIndirectObject(at: offset, expectedObjNum: objNum) {
                    objects[objNum] = parsed
                }
            case .compressed(let objStmNum, let index):
                objStmGroups[objStmNum, default: []].append((objNum, index))
            case .free:
                break
            }
        }

        // Second pass: resolve indirect /Length references on streams if any were parsed lazily,
        // and unpack all /ObjStm (PDF 1.5+ object streams)
        let tempGraph = PDFObjectGraph(objects: objects, trailer: trailerDict, pdfVersion: version, originalByteCount: data.count)
        for (objStmNum, members) in objStmGroups {
            guard case .stream(let stmDict, let rawData) = tempGraph.objects[objStmNum],
                  let decoded = tempGraph.decodeStreamData(dict: stmDict, rawData: rawData),
                  let first = tempGraph.resolveInt(stmDict["First"]),
                  let count = tempGraph.resolveInt(stmDict["N"]) else {
                continue
            }
            let stmBytes = [UInt8](decoded)
            let stmParser = PDFRawParser(bytes: stmBytes)
            var headerPairs: [(objNum: Int, relOffset: Int)] = []
            headerPairs.reserveCapacity(count)
            var cursor = 0
            for _ in 0..<count {
                guard let nVal = stmParser.parseValue(at: &cursor), let n = nVal.intValue,
                      let oVal = stmParser.parseValue(at: &cursor), let o = oVal.intValue else { break }
                headerPairs.append((n, o))
            }
            let wantedSet = Set(members.map(\.objNum))
            for pair in headerPairs where wantedSet.contains(pair.objNum) {
                var valCursor = first + pair.relOffset
                guard valCursor >= 0 && valCursor < stmBytes.count else { continue }
                if let val = stmParser.parseValue(at: &valCursor) {
                    objects[pair.objNum] = val
                }
            }
        }

        // Clean up ObjStm and XRef stream objects themselves (they are container artifacts, not document content)
        for (num, val) in objects {
            if case .stream(let dict, _) = val,
               let typeName = dict["Type"]?.nameValue,
               (typeName == "ObjStm" || typeName == "XRef") {
                objects.removeValue(forKey: num)
            }
        }

        // Keep only standard trailer keys (drop Prev, XRefStm, Filter, W, Index, Length, Type, Size)
        var cleanTrailer: [String: PDFValue] = [:]
        if let root = trailerDict["Root"] { cleanTrailer["Root"] = root }
        if let info = trailerDict["Info"] { cleanTrailer["Info"] = info }
        if let id = trailerDict["ID"] { cleanTrailer["ID"] = id }

        return PDFObjectGraph(
            objects: objects,
            trailer: cleanTrailer,
            pdfVersion: version,
            originalByteCount: data.count
        )
    }

    // MARK: - Serialization

    public func serialize(useObjectStreams: Bool = true) throws -> Data {
        guard trailer["Root"] != nil else { throw PDFOptimizerError.writeFailed }

        // 1. Collect reachable objects from Root + Info
        var reachable: Set<Int> = []
        var queue: [Int] = []
        for key in ["Root", "Info"] {
            if let rootRef = trailer[key]?.refObjectNumber, objects[rootRef] != nil {
                if reachable.insert(rootRef).inserted {
                    queue.append(rootRef)
                }
            }
        }
        var qIdx = 0
        while qIdx < queue.count {
            let cur = queue[qIdx]
            qIdx += 1
            guard let val = objects[cur] else { continue }
            var refs: Set<Int> = []
            val.collectReferences(into: &refs)
            for r in refs where objects[r] != nil {
                if reachable.insert(r).inserted {
                    queue.append(r)
                }
            }
        }

        // 2. Assign compact sequential object numbers 1...N (deterministic order)
        let sortedOld = reachable.sorted()
        var remap: [Int: Int] = [:]
        remap.reserveCapacity(sortedOld.count)
        for (idx, oldNum) in sortedOld.enumerated() {
            remap[oldNum] = idx + 1
        }

        var remappedObjects: [Int: PDFValue] = [:]
        remappedObjects.reserveCapacity(sortedOld.count)
        for oldNum in sortedOld {
            if let newNum = remap[oldNum], let val = objects[oldNum] {
                remappedObjects[newNum] = val.remappingReferences(remap)
            }
        }
        var remappedTrailer: [String: PDFValue] = [:]
        for (k, v) in trailer {
            remappedTrailer[k] = v.remappingReferences(remap)
        }

        let rootNewNum = remappedTrailer["Root"]?.refObjectNumber ?? 1

        if useObjectStreams && remappedObjects.count >= 8 {
            return serializeWithObjectStreams(
                objects: remappedObjects,
                trailer: remappedTrailer,
                rootObjNum: rootNewNum
            )
        } else {
            return serializeClassic(
                objects: remappedObjects,
                trailer: remappedTrailer
            )
        }
    }

    private func serializeClassic(objects: [Int: PDFValue], trailer: [String: PDFValue]) -> Data {
        var out = Data()
        out.reserveCapacity(max(4096, originalByteCount / 2))
        out.append(contentsOf: "%PDF-1.7\n%\u{00E2}\u{00E3}\u{00CF}\u{00D3}\n".utf8)

        let maxObj = objects.keys.max() ?? 0
        var offsets = [Int](repeating: 0, count: maxObj + 1)

        for num in 1...maxObj {
            guard let val = objects[num] else { continue }
            offsets[num] = out.count
            out.append(contentsOf: "\(num) 0 obj\n".utf8)
            writePDFValue(val, into: &out)
            out.append(contentsOf: "\nendobj\n".utf8)
        }

        let xrefOffset = out.count
        out.append(contentsOf: "xref\n0 \(maxObj + 1)\n0000000000 65535 f \n".utf8)
        for num in 1...maxObj {
            let line = String(format: "%010d 00000 n \n", offsets[num])
            out.append(contentsOf: line.utf8)
        }

        var finalTrailer = trailer
        finalTrailer["Size"] = .int(Int64(maxObj + 1))
        out.append(contentsOf: "trailer\n".utf8)
        writePDFValue(.dict(finalTrailer), into: &out)
        out.append(contentsOf: "\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8)
        return out
    }

    private func serializeWithObjectStreams(
        objects: [Int: PDFValue],
        trailer: [String: PDFValue],
        rootObjNum: Int
    ) -> Data {
        var out = Data()
        out.reserveCapacity(max(4096, originalByteCount / 2))
        out.append(contentsOf: "%PDF-1.7\n%\u{00E2}\u{00E3}\u{00CF}\u{00D3}\n".utf8)

        // Separate stream objects & Root (written directly) from packable non-stream objects
        var directNums: [Int] = []
        var packableNums: [Int] = []
        let baseMax = objects.keys.max() ?? 0
        for num in 1...baseMax {
            guard let val = objects[num] else { continue }
            if num == rootObjNum {
                directNums.append(num)
            } else if case .stream = val {
                directNums.append(num)
            } else {
                packableNums.append(num)
            }
        }

        // XRef entry table: (type, field2, field3)
        // type 0 = free, type 1 = offset, type 2 = (objStmNum, indexInStm)
        var xrefTable: [Int: (UInt8, UInt32, UInt16)] = [:]

        // Write direct objects
        for num in directNums {
            guard let val = objects[num] else { continue }
            let offset = out.count
            xrefTable[num] = (1, UInt32(offset), 0)
            out.append(contentsOf: "\(num) 0 obj\n".utf8)
            writePDFValue(val, into: &out)
            out.append(contentsOf: "\nendobj\n".utf8)
        }

        // Pack non-stream objects in batches of 100 into /ObjStm streams
        var nextNum = baseMax + 1
        let batchSize = 100
        var i = 0
        while i < packableNums.count {
            let end = min(i + batchSize, packableNums.count)
            let batch = packableNums[i..<end]
            i = end

            let objStmNum = nextNum
            nextNum += 1

            var headerStr = ""
            var bodyData = Data()
            for (idx, objNum) in batch.enumerated() {
                guard let val = objects[objNum] else { continue }
                let relOffset = bodyData.count
                headerStr += "\(objNum) \(relOffset) "
                writePDFValue(val, into: &bodyData)
                bodyData.append(0x0A) // '\n'
                xrefTable[objNum] = (2, UInt32(objStmNum), UInt16(idx))
            }

            let headerBytes = Data(headerStr.utf8)
            var uncompressed = Data()
            uncompressed.reserveCapacity(headerBytes.count + bodyData.count)
            uncompressed.append(headerBytes)
            uncompressed.append(bodyData)

            let compressed = PDFStreamCodec.flateCompress(uncompressed, level: Z_BEST_COMPRESSION) ?? uncompressed
            let useFlate = compressed.count < uncompressed.count
            let finalStreamData = useFlate ? compressed : uncompressed

            var stmDict: [String: PDFValue] = [
                "Type": .name("ObjStm"),
                "N": .int(Int64(batch.count)),
                "First": .int(Int64(headerBytes.count)),
                "Length": .int(Int64(finalStreamData.count)),
            ]
            if useFlate {
                stmDict["Filter"] = .name("FlateDecode")
            }

            let offset = out.count
            xrefTable[objStmNum] = (1, UInt32(offset), 0)
            out.append(contentsOf: "\(objStmNum) 0 obj\n".utf8)
            writePDFValue(.stream(dict: stmDict, data: finalStreamData), into: &out)
            out.append(contentsOf: "\nendobj\n".utf8)
        }

        // Write /XRef stream object
        let xrefObjNum = nextNum
        let totalSize = xrefObjNum + 1
        let xrefOffset = out.count
        xrefTable[xrefObjNum] = (1, UInt32(xrefOffset), 0)

        // /W [1, 4, 2] -> 7 bytes per entry
        var rawXRef = Data(count: totalSize * 7)
        rawXRef.withUnsafeMutableBytes { buf in
            let p = buf.bindMemory(to: UInt8.self)
            // Entry 0: free head
            p[0] = 0; p[1] = 0; p[2] = 0; p[3] = 0; p[4] = 0; p[5] = 0xFF; p[6] = 0xFF
            for num in 1..<totalSize {
                let off = num * 7
                if let entry = xrefTable[num] {
                    p[off] = entry.0
                    p[off + 1] = UInt8((entry.1 >> 24) & 0xFF)
                    p[off + 2] = UInt8((entry.1 >> 16) & 0xFF)
                    p[off + 3] = UInt8((entry.1 >> 8) & 0xFF)
                    p[off + 4] = UInt8(entry.1 & 0xFF)
                    p[off + 5] = UInt8((entry.2 >> 8) & 0xFF)
                    p[off + 6] = UInt8(entry.2 & 0xFF)
                }
            }
        }

        let compressedXRef = PDFStreamCodec.flateCompress(rawXRef, level: Z_BEST_COMPRESSION) ?? rawXRef
        let useFlateXRef = compressedXRef.count < rawXRef.count
        let finalXRefData = useFlateXRef ? compressedXRef : rawXRef

        var xrefDict = trailer
        xrefDict["Type"] = .name("XRef")
        xrefDict["Size"] = .int(Int64(totalSize))
        xrefDict["W"] = .array([.int(1), .int(4), .int(2)])
        xrefDict["Length"] = .int(Int64(finalXRefData.count))
        if useFlateXRef {
            xrefDict["Filter"] = .name("FlateDecode")
        }

        out.append(contentsOf: "\(xrefObjNum) 0 obj\n".utf8)
        writePDFValue(.stream(dict: xrefDict, data: finalXRefData), into: &out)
        out.append(contentsOf: "\nendobj\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8)
        return out
    }

    private func writePDFValue(_ value: PDFValue, into out: inout Data) {
        switch value {
        case .null:
            out.append(contentsOf: "null".utf8)
        case .bool(let b):
            out.append(contentsOf: (b ? "true" : "false").utf8)
        case .int(let n):
            out.append(contentsOf: "\(n)".utf8)
        case .real(let r):
            if r.isFinite {
                let s = formatPDFReal(r)
                out.append(contentsOf: s.utf8)
            } else {
                out.append(contentsOf: "0".utf8)
            }
        case .name(let name):
            out.append(0x2F) // '/'
            for byte in name.utf8 {
                if byte < 0x21 || byte > 0x7E || byte == 0x23 || isPDFDelimiter(byte) {
                    let esc = String(format: "#%02X", byte)
                    out.append(contentsOf: esc.utf8)
                } else {
                    out.append(byte)
                }
            }
        case .string(let data):
            out.append(0x28) // '('
            for byte in data {
                switch byte {
                case 0x28: out.append(contentsOf: "\\(".utf8)
                case 0x29: out.append(contentsOf: "\\)".utf8)
                case 0x5C: out.append(contentsOf: "\\\\".utf8)
                case 0x0A: out.append(contentsOf: "\\n".utf8)
                case 0x0D: out.append(contentsOf: "\\r".utf8)
                case 0x09: out.append(contentsOf: "\\t".utf8)
                default: out.append(byte)
                }
            }
            out.append(0x29) // ')'
        case .hexString(let data):
            out.append(0x3C) // '<'
            let hexChars: [UInt8] = Array("0123456789ABCDEF".utf8)
            for byte in data {
                out.append(hexChars[Int(byte >> 4)])
                out.append(hexChars[Int(byte & 0x0F)])
            }
            out.append(0x3E) // '>'
        case .array(let items):
            out.append(0x5B) // '['
            for (idx, item) in items.enumerated() {
                if idx > 0 { out.append(0x20) }
                writePDFValue(item, into: &out)
            }
            out.append(0x5D) // ']'
        case .dict(let dict):
            writePDFDict(dict, into: &out)
        case .ref(let num, let gen):
            out.append(contentsOf: "\(num) \(gen) R".utf8)
        case .stream(var dict, let data):
            dict["Length"] = .int(Int64(data.count))
            writePDFDict(dict, into: &out)
            out.append(contentsOf: "\nstream\n".utf8)
            out.append(data)
            out.append(contentsOf: "\nendstream".utf8)
        }
    }

    private func writePDFDict(_ dict: [String: PDFValue], into out: inout Data) {
        out.append(contentsOf: "<<".utf8)
        for key in dict.keys.sorted() {
            guard let val = dict[key] else { continue }
            writePDFValue(.name(key), into: &out)
            out.append(0x20)
            writePDFValue(val, into: &out)
        }
        out.append(contentsOf: ">>".utf8)
    }

    private func formatPDFReal(_ value: Double) -> String {
        if abs(value - value.rounded()) < 1e-6 && abs(value) < 1e12 {
            return String(Int64(value.rounded()))
        }
        var s = String(format: "%.5f", value)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }
}

// MARK: - Low-Level PDF Byte Parser

private enum XRefEntry {
    case free
    case inUse(offset: Int, gen: Int)
    case compressed(objStmNum: Int, index: Int)
}

private final class PDFRawParser {
    let bytes: [UInt8]

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    func parseXRefChain() throws -> ([Int: XRefEntry], [String: PDFValue]) {
        // Locate last `startxref` near EOF
        let searchStart = max(0, bytes.count - 4096)
        guard let sxRange = findLastSubsequence([UInt8]("startxref".utf8), in: bytes, range: searchStart..<bytes.count) else {
            return try fallbackScanObjects()
        }
        var cursor = sxRange.upperBound
        skipWhitespaceAndComments(&cursor)
        guard let offsetVal = parseNumberOrRef(at: &cursor), let startOffset = offsetVal.intValue,
              startOffset >= 0 && startOffset < bytes.count else {
            return try fallbackScanObjects()
        }

        var entries: [Int: XRefEntry] = [:]
        var newestTrailer: [String: PDFValue]? = nil
        var visitedOffsets: Set<Int> = []
        var pendingOffsets: [Int] = [startOffset]

        while !pendingOffsets.isEmpty {
            let off = pendingOffsets.removeFirst()
            guard off >= 0 && off < bytes.count, visitedOffsets.insert(off).inserted else { continue }

            var c = off
            skipWhitespaceAndComments(&c)
            if matchesASCII("xref", at: c) {
                if let (secEntries, trailer) = parseClassicXRef(at: &c) {
                    for (k, v) in secEntries where entries[k] == nil {
                        entries[k] = v
                    }
                    if newestTrailer == nil { newestTrailer = trailer }
                    if let xrefStm = trailer["XRefStm"]?.intValue {
                        pendingOffsets.append(xrefStm)
                    }
                    if let prev = trailer["Prev"]?.intValue {
                        pendingOffsets.append(prev)
                    }
                }
            } else {
                // PDF 1.5+ Cross-Reference Stream
                if let (secEntries, trailer) = parseXRefStream(at: c) {
                    for (k, v) in secEntries where entries[k] == nil {
                        entries[k] = v
                    }
                    if newestTrailer == nil { newestTrailer = trailer }
                    if let prev = trailer["Prev"]?.intValue {
                        pendingOffsets.append(prev)
                    }
                }
            }
        }

        guard let trailer = newestTrailer, !entries.isEmpty else {
            return try fallbackScanObjects()
        }
        return (entries, trailer)
    }

    private func parseClassicXRef(at cursor: inout Int) -> ([Int: XRefEntry], [String: PDFValue])? {
        guard matchesASCII("xref", at: cursor) else { return nil }
        cursor += 4
        var entries: [Int: XRefEntry] = [:]

        while cursor < bytes.count {
            skipWhitespaceAndComments(&cursor)
            if matchesASCII("trailer", at: cursor) {
                cursor += 7
                skipWhitespaceAndComments(&cursor)
                guard let trailerVal = parseValue(at: &cursor), case .dict(let dict) = trailerVal else {
                    return nil
                }
                return (entries, dict)
            }
            guard let startVal = parseNumberOrRef(at: &cursor), let startNum = startVal.intValue,
                  let countVal = parseNumberOrRef(at: &cursor), let count = countVal.intValue else {
                break
            }
            for i in 0..<count {
                skipWhitespaceAndComments(&cursor)
                guard let offVal = parseNumberOrRef(at: &cursor), let off = offVal.intValue,
                      let genVal = parseNumberOrRef(at: &cursor), let gen = genVal.intValue else {
                    break
                }
                skipWhitespaceAndComments(&cursor)
                guard cursor < bytes.count else { break }
                let flag = bytes[cursor]
                cursor += 1
                let objNum = startNum + i
                if flag == 0x6E { // 'n'
                    entries[objNum] = .inUse(offset: off, gen: gen)
                } else {
                    entries[objNum] = .free
                }
            }
        }
        return nil
    }

    private func parseXRefStream(at offset: Int) -> ([Int: XRefEntry], [String: PDFValue])? {
        guard let obj = parseIndirectObject(at: offset, expectedObjNum: nil),
              case .stream(let dict, let rawData) = obj,
              dict["Type"]?.nameValue == "XRef",
              let wArr = dict["W"]?.arrayValue, wArr.count == 3,
              let w0 = wArr[0].intValue, let w1 = wArr[1].intValue, let w2 = wArr[2].intValue else {
            return nil
        }

        let tempGraph = PDFObjectGraph(objects: [:], trailer: dict)
        guard let decoded = tempGraph.decodeStreamData(dict: dict, rawData: rawData) else { return nil }
        let decBytes = [UInt8](decoded)
        let entrySize = w0 + w1 + w2
        guard entrySize > 0 else { return nil }

        let size = dict["Size"]?.intValue ?? 0
        var indexPairs: [(Int, Int)] = []
        if let idxArr = dict["Index"]?.arrayValue, idxArr.count >= 2 {
            var k = 0
            while k + 1 < idxArr.count {
                if let s = idxArr[k].intValue, let c = idxArr[k + 1].intValue {
                    indexPairs.append((s, c))
                }
                k += 2
            }
        } else {
            indexPairs = [(0, size)]
        }

        var entries: [Int: XRefEntry] = [:]
        var pos = 0
        for (startNum, count) in indexPairs {
            for i in 0..<count {
                guard pos + entrySize <= decBytes.count else { break }
                let typeVal = w0 == 0 ? 1 : readBigEndianInt(decBytes, pos, w0)
                let f2 = w1 == 0 ? 0 : readBigEndianInt(decBytes, pos + w0, w1)
                let f3 = w2 == 0 ? 0 : readBigEndianInt(decBytes, pos + w0 + w1, w2)
                pos += entrySize

                let objNum = startNum + i
                switch typeVal {
                case 0:
                    entries[objNum] = .free
                case 1:
                    entries[objNum] = .inUse(offset: f2, gen: f3)
                case 2:
                    entries[objNum] = .compressed(objStmNum: f2, index: f3)
                default:
                    break
                }
            }
        }
        return (entries, dict)
    }

    private func fallbackScanObjects() throws -> ([Int: XRefEntry], [String: PDFValue]) {
        // Emergency scan for `N G obj` and `trailer` if startxref is damaged
        var entries: [Int: XRefEntry] = [:]
        var trailer: [String: PDFValue]? = nil
        var i = 0
        while i < bytes.count {
            if bytes[i] >= 0x30 && bytes[i] <= 0x39 {
                let start = i
                var c = i
                if let n = parseNumberOrRef(at: &c)?.intValue,
                   let g = parseNumberOrRef(at: &c)?.intValue {
                    skipWhitespaceAndComments(&c)
                    if matchesASCII("obj", at: c) && (c + 3 >= bytes.count || isPDFWhitespaceOrDelimiter(bytes[c + 3])) {
                        entries[n] = .inUse(offset: start, gen: g)
                        i = c + 3
                        continue
                    }
                }
            } else if bytes[i] == 0x74 && matchesASCII("trailer", at: i) {
                var c = i + 7
                skipWhitespaceAndComments(&c)
                if let val = parseValue(at: &c), case .dict(let d) = val {
                    trailer = d
                }
            }
            i += 1
        }
        guard let trailer, !entries.isEmpty else { throw PDFOptimizerError.invalidPDF }
        return (entries, trailer)
    }

    func parseIndirectObject(at offset: Int, expectedObjNum: Int?) -> PDFValue? {
        guard offset >= 0 && offset < bytes.count else { return nil }
        var cursor = offset
        skipWhitespaceAndComments(&cursor)
        guard let objNum = parseNumberOrRef(at: &cursor)?.intValue,
              let _ = parseNumberOrRef(at: &cursor)?.intValue else { return nil }
        if let expectedObjNum, objNum != expectedObjNum {
            // Still accept if offset was slightly off, unless completely wrong
        }
        skipWhitespaceAndComments(&cursor)
        guard matchesASCII("obj", at: cursor) else { return nil }
        cursor += 3
        guard let val = parseValue(at: &cursor) else { return nil }

        // Check if followed by `stream`
        if case .dict(let dict) = val {
            var probe = cursor
            skipWhitespaceAndComments(&probe)
            if matchesASCII("stream", at: probe) {
                probe += 6
                // PDF spec: stream keyword followed by CRLF or LF (or CR)
                if probe < bytes.count && bytes[probe] == 0x0D {
                    probe += 1
                    if probe < bytes.count && bytes[probe] == 0x0A { probe += 1 }
                } else if probe < bytes.count && bytes[probe] == 0x0A {
                    probe += 1
                }
                let streamStart = probe
                let length = resolveDirectLength(dict["Length"], fromStreamStart: streamStart)
                let streamEnd = min(bytes.count, streamStart + max(0, length))
                let streamData = Data(bytes[streamStart..<streamEnd])
                return .stream(dict: dict, data: streamData)
            }
        }
        return val
    }

    private func resolveDirectLength(_ lengthVal: PDFValue?, fromStreamStart streamStart: Int) -> Int {
        if let directLen = lengthVal?.intValue, directLen >= 0, streamStart + directLen <= bytes.count {
            // Verify `endstream` appears near streamStart + directLen
            var probe = streamStart + directLen
            while probe < bytes.count && (bytes[probe] == 0x0D || bytes[probe] == 0x0A || bytes[probe] == 0x20) {
                probe += 1
            }
            if matchesASCII("endstream", at: probe) {
                return directLen
            }
        }
        // Fallback: scan for `endstream`
        if let endRange = findSubsequence([UInt8]("endstream".utf8), in: bytes, range: streamStart..<bytes.count) {
            var end = endRange.lowerBound
            // Strip single trailing EOL before endstream
            if end > streamStart && bytes[end - 1] == 0x0A {
                end -= 1
                if end > streamStart && bytes[end - 1] == 0x0D {
                    end -= 1
                }
            } else if end > streamStart && bytes[end - 1] == 0x0D {
                end -= 1
            }
            return max(0, end - streamStart)
        }
        return max(0, bytes.count - streamStart)
    }

    func parseValue(at cursor: inout Int) -> PDFValue? {
        skipWhitespaceAndComments(&cursor)
        guard cursor < bytes.count else { return nil }
        let b = bytes[cursor]

        switch b {
        case 0x2F: // '/' Name
            return parseName(at: &cursor)
        case 0x28: // '(' Literal string
            return parseLiteralString(at: &cursor)
        case 0x3C: // '<' Hex string or '<<' Dict
            if cursor + 1 < bytes.count && bytes[cursor + 1] == 0x3C {
                return parseDict(at: &cursor)
            } else {
                return parseHexString(at: &cursor)
            }
        case 0x5B: // '[' Array
            return parseArray(at: &cursor)
        case 0x74: // 'true'
            if matchesASCII("true", at: cursor) {
                cursor += 4
                return .bool(true)
            }
            return nil
        case 0x66: // 'false'
            if matchesASCII("false", at: cursor) {
                cursor += 5
                return .bool(false)
            }
            return nil
        case 0x6E: // 'null'
            if matchesASCII("null", at: cursor) {
                cursor += 4
                return .null
            }
            return nil
        default:
            return parseNumberOrRef(at: &cursor)
        }
    }

    private func parseName(at cursor: inout Int) -> PDFValue {
        cursor += 1 // skip '/'
        var raw: [UInt8] = []
        while cursor < bytes.count {
            let b = bytes[cursor]
            if isPDFWhitespaceOrDelimiter(b) { break }
            if b == 0x23 && cursor + 2 < bytes.count,
               let hi = PDFStreamCodec.hexDigitValue(bytes[cursor + 1]),
               let lo = PDFStreamCodec.hexDigitValue(bytes[cursor + 2]) {
                raw.append((hi << 4) | lo)
                cursor += 3
            } else {
                raw.append(b)
                cursor += 1
            }
        }
        let str = String(bytes: raw, encoding: .utf8) ?? String(bytes: raw, encoding: .isoLatin1) ?? ""
        return .name(str)
    }

    private func parseLiteralString(at cursor: inout Int) -> PDFValue {
        cursor += 1 // skip '('
        var out: [UInt8] = []
        var depth = 1
        while cursor < bytes.count && depth > 0 {
            let b = bytes[cursor]
            cursor += 1
            if b == 0x5C && cursor < bytes.count { // '\'
                let esc = bytes[cursor]
                cursor += 1
                switch esc {
                case 0x6E: out.append(0x0A) // \n
                case 0x72: out.append(0x0D) // \r
                case 0x74: out.append(0x09) // \t
                case 0x62: out.append(0x08) // \b
                case 0x66: out.append(0x0C) // \f
                case 0x28: out.append(0x28) // \(
                case 0x29: out.append(0x29) // \)
                case 0x5C: out.append(0x5C) // \\
                case 0x0A: break // line continuation
                case 0x0D:
                    if cursor < bytes.count && bytes[cursor] == 0x0A { cursor += 1 }
                case 0x30...0x37:
                    var oct = Int(esc - 0x30)
                    for _ in 0..<2 {
                        if cursor < bytes.count && bytes[cursor] >= 0x30 && bytes[cursor] <= 0x37 {
                            oct = oct * 8 + Int(bytes[cursor] - 0x30)
                            cursor += 1
                        } else {
                            break
                        }
                    }
                    out.append(UInt8(oct & 0xFF))
                default:
                    out.append(esc)
                }
            } else if b == 0x28 {
                depth += 1
                out.append(b)
            } else if b == 0x29 {
                depth -= 1
                if depth > 0 { out.append(b) }
            } else {
                out.append(b)
            }
        }
        return .string(Data(out))
    }

    private func parseHexString(at cursor: inout Int) -> PDFValue {
        cursor += 1 // skip '<'
        var out: [UInt8] = []
        var hi: UInt8? = nil
        while cursor < bytes.count {
            let b = bytes[cursor]
            cursor += 1
            if b == 0x3E { break } // '>'
            if let v = PDFStreamCodec.hexDigitValue(b) {
                if let h = hi {
                    out.append((h << 4) | v)
                    hi = nil
                } else {
                    hi = v
                }
            }
        }
        if let h = hi { out.append(h << 4) }
        return .hexString(Data(out))
    }

    private func parseArray(at cursor: inout Int) -> PDFValue {
        cursor += 1 // skip '['
        var items: [PDFValue] = []
        while cursor < bytes.count {
            skipWhitespaceAndComments(&cursor)
            guard cursor < bytes.count else { break }
            if bytes[cursor] == 0x5D { // ']'
                cursor += 1
                break
            }
            guard let item = parseValue(at: &cursor) else { break }
            items.append(item)
        }
        return .array(items)
    }

    private func parseDict(at cursor: inout Int) -> PDFValue {
        cursor += 2 // skip '<<'
        var dict: [String: PDFValue] = [:]
        while cursor < bytes.count {
            skipWhitespaceAndComments(&cursor)
            guard cursor < bytes.count else { break }
            if bytes[cursor] == 0x3E && cursor + 1 < bytes.count && bytes[cursor + 1] == 0x3E {
                cursor += 2
                break
            }
            guard bytes[cursor] == 0x2F, case .name(let key) = parseName(at: &cursor) else {
                // Skip unexpected token to avoid infinite loop
                cursor += 1
                continue
            }
            guard let val = parseValue(at: &cursor) else { break }
            if val != .null {
                dict[key] = val
            }
        }
        return .dict(dict)
    }

    private func parseNumberOrRef(at cursor: inout Int) -> PDFValue? {
        skipWhitespaceAndComments(&cursor)
        let start = cursor
        guard start < bytes.count else { return nil }
        var hasDot = false
        var idx = start
        if bytes[idx] == 0x2B || bytes[idx] == 0x2D { idx += 1 } // '+' or '-'
        var digitCount = 0
        while idx < bytes.count {
            let b = bytes[idx]
            if b >= 0x30 && b <= 0x39 {
                digitCount += 1
                idx += 1
            } else if b == 0x2E && !hasDot {
                hasDot = true
                idx += 1
            } else {
                break
            }
        }
        guard digitCount > 0 else { return nil }
        let token = String(bytes: bytes[start..<idx], encoding: .ascii) ?? ""
        cursor = idx

        if !hasDot, let firstInt = Int64(token) {
            // Look ahead for `<gen> R` indirect reference
            let saved = cursor
            skipWhitespaceAndComments(&cursor)
            if cursor < bytes.count && bytes[cursor] >= 0x30 && bytes[cursor] <= 0x39 {
                let gStart = cursor
                while cursor < bytes.count && bytes[cursor] >= 0x30 && bytes[cursor] <= 0x39 {
                    cursor += 1
                }
                let gStr = String(bytes: bytes[gStart..<cursor], encoding: .ascii) ?? ""
                skipWhitespaceAndComments(&cursor)
                if cursor < bytes.count && bytes[cursor] == 0x52 && // 'R'
                   (cursor + 1 >= bytes.count || isPDFWhitespaceOrDelimiter(bytes[cursor + 1])),
                   let genInt = Int(gStr), firstInt > 0 {
                    cursor += 1
                    return .ref(Int(firstInt), genInt)
                }
            }
            cursor = saved
            return .int(firstInt)
        }
        if let d = Double(token) {
            return .real(d)
        }
        return nil
    }

    private func skipWhitespaceAndComments(_ cursor: inout Int) {
        while cursor < bytes.count {
            let b = bytes[cursor]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0C || b == 0x00 {
                cursor += 1
            } else if b == 0x25 { // '%' comment
                cursor += 1
                while cursor < bytes.count && bytes[cursor] != 0x0A && bytes[cursor] != 0x0D {
                    cursor += 1
                }
            } else {
                break
            }
        }
    }

    private func matchesASCII(_ str: String, at offset: Int) -> Bool {
        let target = Array(str.utf8)
        guard offset >= 0 && offset + target.count <= bytes.count else { return false }
        for i in 0..<target.count {
            if bytes[offset + i] != target[i] { return false }
        }
        return true
    }

    private func readBigEndianInt(_ data: [UInt8], _ offset: Int, _ width: Int) -> Int {
        var val = 0
        for i in 0..<width {
            val = (val << 8) | Int(data[offset + i])
        }
        return val
    }
}

// MARK: - Byte Helpers

@inline(__always)
private func isPDFDelimiter(_ b: UInt8) -> Bool {
    switch b {
    case 0x28, 0x29, 0x3C, 0x3E, 0x5B, 0x5D, 0x7B, 0x7D, 0x2F, 0x25: return true
    default: return false
    }
}

@inline(__always)
private func isPDFWhitespaceOrDelimiter(_ b: UInt8) -> Bool {
    switch b {
    case 0x00, 0x09, 0x0A, 0x0C, 0x0D, 0x20: return true
    default: return isPDFDelimiter(b)
    }
}

private func findSubsequence(_ needle: [UInt8], in haystack: [UInt8], range: Range<Int>) -> Range<Int>? {
    guard !needle.isEmpty, range.lowerBound >= 0, range.upperBound <= haystack.count,
          range.count >= needle.count else { return nil }
    let limit = range.upperBound - needle.count
    var i = range.lowerBound
    while i <= limit {
        if haystack[i] == needle[0] {
            var matched = true
            for j in 1..<needle.count {
                if haystack[i + j] != needle[j] {
                    matched = false
                    break
                }
            }
            if matched { return i..<(i + needle.count) }
        }
        i += 1
    }
    return nil
}

private func findLastSubsequence(_ needle: [UInt8], in haystack: [UInt8], range: Range<Int>) -> Range<Int>? {
    guard !needle.isEmpty, range.lowerBound >= 0, range.upperBound <= haystack.count,
          range.count >= needle.count else { return nil }
    var i = range.upperBound - needle.count
    while i >= range.lowerBound {
        if haystack[i] == needle[0] {
            var matched = true
            for j in 1..<needle.count {
                if haystack[i + j] != needle[j] {
                    matched = false
                    break
                }
            }
            if matched { return i..<(i + needle.count) }
        }
        i -= 1
    }
    return nil
}
