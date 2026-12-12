import CryptoKit
import Foundation
import zlib

public struct PDFStructuralPassStats: Sendable {
    public var strippedPrivateDataCount: Int = 0
    public var deduplicatedObjectsCount: Int = 0
    public var orphanObjectsRemovedCount: Int = 0
    public var recompressedStreamsCount: Int = 0
}

public enum PDFStructuralOptimizer {

    // MARK: - Role Classification & Size Breakdown

    public static func computeBreakdown(graph: PDFObjectGraph, totalFileBytes: Int) -> PDFSizeBreakdown {
        var fontRefs: Set<Int> = []
        var iccRefs: Set<Int> = []
        var privateRefs: Set<Int> = []
        var thumbRefs: Set<Int> = []
        var metadataRefs: Set<Int> = []
        var contentRefs: Set<Int> = []

        for (_, val) in graph.objects {
            guard let dict = val.dictValue else { continue }

            // Private app data references (Illustrator / Photoshop / InDesign)
            for (k, v) in dict where k == "PieceInfo" || k == "AIMetaData" || k.hasPrefix("AIPrivateData") {
                collectSubtreeRefs(from: v, in: graph, into: &privateRefs)
            }

            // Thumbnails
            if let t = dict["Thumb"] {
                collectSubtreeRefs(from: t, in: graph, into: &thumbRefs)
            }

            // Metadata
            if let m = dict["Metadata"] {
                m.collectReferences(into: &metadataRefs)
            }

            // Fonts
            for fk in ["FontFile", "FontFile2", "FontFile3", "ToUnicode", "CIDSet"] {
                if let fv = dict[fk] {
                    fv.collectReferences(into: &fontRefs)
                }
            }

            // ICC profiles
            if let destProfile = dict["DestOutputProfile"] {
                destProfile.collectReferences(into: &iccRefs)
            }
            if let cs = graph.resolve(dict["ColorSpace"]), case .array(let arr) = cs,
               arr.count >= 2, arr[0].nameValue == "ICCBased" {
                arr[1].collectReferences(into: &iccRefs)
            }

            // Page content streams
            if dict["Type"]?.nameValue == "Page", let contents = dict["Contents"] {
                contents.collectReferences(into: &contentRefs)
            }
        }

        // Also check top-level arrays for [/ICCBased N 0 R]
        for (_, val) in graph.objects {
            if case .array(let arr) = val, arr.count >= 2, arr[0].nameValue == "ICCBased" {
                arr[1].collectReferences(into: &iccRefs)
            }
        }

        var breakdown = PDFSizeBreakdown()
        var accountedStreamBytes = 0

        for (objNum, val) in graph.objects {
            guard case .stream(let dict, let data) = val else { continue }
            let size = data.count
            accountedStreamBytes += size

            if privateRefs.contains(objNum) {
                breakdown.privateAppDataBytes += size
            } else if thumbRefs.contains(objNum) || metadataRefs.contains(objNum) || dict["Type"]?.nameValue == "Metadata" {
                breakdown.metadataAndThumbsBytes += size
            } else if dict["Subtype"]?.nameValue == "Image" {
                breakdown.imagesBytes += size
            } else if fontRefs.contains(objNum) || dict["Subtype"]?.nameValue == "Type1C" || dict["Subtype"]?.nameValue == "CIDFontType0C" || dict["Subtype"]?.nameValue == "OpenType" {
                breakdown.fontsBytes += size
            } else if iccRefs.contains(objNum) {
                breakdown.iccAndColorBytes += size
            } else if contentRefs.contains(objNum) || dict["Subtype"]?.nameValue == "Form" {
                breakdown.contentStreamsBytes += size
            } else {
                breakdown.contentStreamsBytes += size
            }
        }

        breakdown.structureOverheadBytes = max(0, totalFileBytes - accountedStreamBytes)
        return breakdown
    }

    private static func collectSubtreeRefs(from value: PDFValue, in graph: PDFObjectGraph, into set: inout Set<Int>) {
        var direct: Set<Int> = []
        value.collectReferences(into: &direct)
        var queue = Array(direct)
        var idx = 0
        while idx < queue.count {
            let n = queue[idx]
            idx += 1
            guard set.insert(n).inserted, let obj = graph.objects[n] else { continue }
            var childRefs: Set<Int> = []
            obj.collectReferences(into: &childRefs)
            for c in childRefs where !set.contains(c) {
                queue.append(c)
            }
        }
    }

    // MARK: - Lossless Structural Optimization Pass

    @discardableResult
    public static func runLosslessPass(
        graph: PDFObjectGraph,
        options: PDFOptimizationOptions
    ) -> PDFStructuralPassStats {
        var stats = PDFStructuralPassStats()

        // 1. Strip private app data (/PieceInfo, Illustrator private streams, /Thumb, /Metadata)
        if options.stripPrivateAppData || options.stripThumbnails || options.stripMetadata {
            for (objNum, val) in graph.objects {
                let (cleaned, strippedCount) = stripUnwantedKeys(from: val, options: options)
                if strippedCount > 0 {
                    graph.objects[objNum] = cleaned
                    stats.strippedPrivateDataCount += strippedCount
                }
            }
        }

        // 2. Garbage collect unreachable / orphan objects
        stats.orphanObjectsRemovedCount += collectGarbage(in: graph)

        // 3. Recompress non-image streams at zlib level 9 (strictly smaller only)
        if options.recompressContentStreams {
            for (objNum, val) in graph.objects {
                guard case .stream(var dict, let rawData) = val else { continue }
                // Skip images (handled by PDFImageOptimizer) and ObjStm/XRef
                if dict["Subtype"]?.nameValue == "Image" { continue }
                let typeName = dict["Type"]?.nameValue
                if typeName == "ObjStm" || typeName == "XRef" { continue }

                // Only recompress streams with lossless decodable filters (empty, Flate, ASCIIHex, ASCII85)
                let filters = graph.extractFilterNames(from: dict)
                let isSupported = filters.allSatisfy {
                    $0 == "FlateDecode" || $0 == "Fl" || $0 == "ASCIIHexDecode" || $0 == "AHx" || $0 == "ASCII85Decode" || $0 == "A85"
                }
                guard isSupported else { continue }
                guard let decoded = graph.decodeStreamData(dict: dict, rawData: rawData), !decoded.isEmpty else { continue }
                guard let recompressed = PDFStreamCodec.flateCompress(decoded, level: Z_BEST_COMPRESSION) else { continue }

                if recompressed.count < rawData.count {
                    dict["Filter"] = .name("FlateDecode")
                    dict.removeValue(forKey: "DecodeParms")
                    dict["Length"] = .int(Int64(recompressed.count))
                    graph.objects[objNum] = .stream(dict: dict, data: recompressed)
                    stats.recompressedStreamsCount += 1
                }
            }
        }

        // 4. Deduplicate identical streams (images, ICC profiles, fonts, Form XObjects, CMaps) via SHA-256
        if options.deduplicateStreams {
            let deduped = deduplicateIdenticalStreams(in: graph)
            stats.deduplicatedObjectsCount += deduped
            if deduped > 0 {
                stats.orphanObjectsRemovedCount += collectGarbage(in: graph)
            }
        }

        return stats
    }

    private static func stripUnwantedKeys(from value: PDFValue, options: PDFOptimizationOptions) -> (PDFValue, Int) {
        switch value {
        case .dict(var d):
            var removed = 0
            for key in Array(d.keys) {
                if shouldStripKey(key, options: options) {
                    d.removeValue(forKey: key)
                    removed += 1
                } else if let child = d[key] {
                    let (cleanChild, cRemoved) = stripUnwantedKeys(from: child, options: options)
                    if cRemoved > 0 {
                        d[key] = cleanChild
                        removed += cRemoved
                    }
                }
            }
            return (.dict(d), removed)

        case .stream(var d, let data):
            var removed = 0
            for key in Array(d.keys) {
                if shouldStripKey(key, options: options) {
                    d.removeValue(forKey: key)
                    removed += 1
                }
            }
            return (.stream(dict: d, data: data), removed)

        case .array(let arr):
            var removed = 0
            let cleaned = arr.map { item -> PDFValue in
                let (c, r) = stripUnwantedKeys(from: item, options: options)
                removed += r
                return c
            }
            return (.array(cleaned), removed)

        default:
            return (value, 0)
        }
    }

    private static func shouldStripKey(_ key: String, options: PDFOptimizationOptions) -> Bool {
        if options.stripPrivateAppData {
            if key == "PieceInfo" || key == "AIMetaData" || key.hasPrefix("AIPrivateData") || key == "Alternates" {
                return true
            }
        }
        if options.stripThumbnails && key == "Thumb" {
            return true
        }
        if options.stripMetadata && key == "Metadata" {
            return true
        }
        return false
    }

    @discardableResult
    public static func collectGarbage(in graph: PDFObjectGraph) -> Int {
        var reachable: Set<Int> = []
        var queue: [Int] = []
        for key in ["Root", "Info"] {
            if let ref = graph.trailer[key]?.refObjectNumber, graph.objects[ref] != nil {
                if reachable.insert(ref).inserted {
                    queue.append(ref)
                }
            }
        }
        var idx = 0
        while idx < queue.count {
            let cur = queue[idx]
            idx += 1
            guard let val = graph.objects[cur] else { continue }
            var refs: Set<Int> = []
            val.collectReferences(into: &refs)
            for r in refs where graph.objects[r] != nil {
                if reachable.insert(r).inserted {
                    queue.append(r)
                }
            }
        }

        let beforeCount = graph.objects.count
        for key in Array(graph.objects.keys) where !reachable.contains(key) {
            graph.objects.removeValue(forKey: key)
        }
        return max(0, beforeCount - graph.objects.count)
    }

    @discardableResult
    public static func deduplicateIdenticalStreams(in graph: PDFObjectGraph) -> Int {
        var hashToCanonical: [String: Int] = [:]
        var remap: [Int: Int] = [:]

        // Deterministic ascending order so lower object numbers become canonical
        for objNum in graph.objects.keys.sorted() {
            guard case .stream(let dict, let data) = graph.objects[objNum] else { continue }
            // Skip tiny streams where deduplication overhead isn't meaningful or could alias empty page streams
            guard data.count >= 64 else { continue }
            let fingerprint = streamFingerprint(dict: dict, data: data)
            if let existing = hashToCanonical[fingerprint] {
                remap[objNum] = existing
            } else {
                hashToCanonical[fingerprint] = objNum
            }
        }

        guard !remap.isEmpty else { return 0 }

        // Rewrite all references in all objects & trailer
        var fullMap: [Int: Int] = [:]
        for objNum in graph.objects.keys {
            fullMap[objNum] = remap[objNum] ?? objNum
        }
        for objNum in Array(graph.objects.keys) {
            if remap[objNum] != nil { continue }
            if let val = graph.objects[objNum] {
                graph.objects[objNum] = val.remappingReferences(fullMap)
            }
        }
        for (k, v) in graph.trailer {
            graph.trailer[k] = v.remappingReferences(fullMap)
        }
        for dup in remap.keys {
            graph.objects.removeValue(forKey: dup)
        }
        return remap.count
    }

    private static func streamFingerprint(dict: [String: PDFValue], data: Data) -> String {
        var hasher = SHA256()
        for key in dict.keys.sorted() where key != "Length" {
            hasher.update(data: Data(key.utf8))
            hasher.update(data: Data([0x3D])) // '='
            if let v = dict[key] {
                hashValue(v, into: &hasher)
            }
            hasher.update(data: Data([0x3B])) // ';'
        }
        hasher.update(data: Data([0x7C])) // '|'
        hasher.update(data: data)
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func hashValue(_ value: PDFValue, into hasher: inout SHA256) {
        switch value {
        case .null: hasher.update(data: Data("N".utf8))
        case .bool(let b): hasher.update(data: Data((b ? "T" : "F").utf8))
        case .int(let n): hasher.update(data: Data("I\(n)".utf8))
        case .real(let r): hasher.update(data: Data("R\(r)".utf8))
        case .name(let s): hasher.update(data: Data("/\(s)".utf8))
        case .string(let d):
            hasher.update(data: Data("S".utf8))
            hasher.update(data: d)
        case .hexString(let d):
            hasher.update(data: Data("H".utf8))
            hasher.update(data: d)
        case .ref(let n, let g): hasher.update(data: Data("&\(n):\(g)".utf8))
        case .array(let arr):
            hasher.update(data: Data("[".utf8))
            for item in arr {
                hashValue(item, into: &hasher)
                hasher.update(data: Data(",".utf8))
            }
            hasher.update(data: Data("]".utf8))
        case .dict(let d):
            hasher.update(data: Data("{".utf8))
            for k in d.keys.sorted() {
                hasher.update(data: Data("\(k):".utf8))
                if let v = d[k] { hashValue(v, into: &hasher) }
                hasher.update(data: Data(";".utf8))
            }
            hasher.update(data: Data("}".utf8))
        case .stream:
            break
        }
    }
}
