import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Image Placement & Analysis Metadata

public struct PDFImagePlacement: Sendable {
    public var pageIndices: Set<Int> = []
    public var maxRenderedWidthPt: Double = 0
    public var maxRenderedHeightPt: Double = 0
    public var maxVisualAreaPt2: Double = 0
    public var clipCoverageRatio: Double = 1.0  // 1.0 = unclipped
}

public struct PDFAnalyzedImage: Sendable {
    public let objectNumber: Int
    public let width: Int
    public let height: Int
    public let bitsPerComponent: Int
    public let originalBytes: Int
    public let originalCodec: String
    public let colorSpaceName: String
    public let isCMYK: Bool
    public let isIndexed: Bool
    public let isSoftMask: Bool
    public let softMaskObjectNumber: Int?
    public let hasHardMask: Bool
    public let imageClass: PDFImageClass
    public let exactColorCount: Int          // <= 513 (capped at 513)
    public let isEffectivelyGrayscale: Bool
    public let isFullyOpaqueAlpha: Bool
    public let isBinaryAlpha: Bool
    public let placement: PDFImagePlacement
    public let effectiveDPI: Double?
    public let rgbaPixels: [UInt8]           // 4 bytes per pixel, sRGB RGBA8888 (empty if not decoded)

    public var isDecodable: Bool { !rgbaPixels.isEmpty }
}

// MARK: - PDF Image Analyzer

public enum PDFImageAnalyzer {

    /// Walks the PDF page tree and scans page + Form XObject content streams to compute exact CTM placements.
    public static func analyzePlacements(in graph: PDFObjectGraph) -> (pageCount: Int, placements: [Int: PDFImagePlacement]) {
        guard let rootDict = graph.resolveDict(graph.trailer["Root"]),
              let pagesRef = rootDict["Pages"] else {
            return (0, [:])
        }

        var pageNodes: [(dict: [String: PDFValue], inheritedResources: [String: PDFValue])] = []
        collectPages(node: pagesRef, inheritedResources: [:], in: graph, into: &pageNodes, depth: 0)

        var placements: [Int: PDFImagePlacement] = [:]
        for (idx, pageEntry) in pageNodes.enumerated() {
            let pageNum = idx + 1
            let pageResources = mergeResources(
                inherited: pageEntry.inheritedResources,
                local: graph.resolveDict(pageEntry.dict["Resources"]) ?? [:]
            )
            let contentData = extractPageContentData(from: pageEntry.dict, in: graph)
            guard !contentData.isEmpty else { continue }
            scanContentStream(
                data: contentData,
                resources: pageResources,
                initialCTM: .identity,
                pageNum: pageNum,
                in: graph,
                placements: &placements,
                depth: 0
            )
        }
        return (pageNodes.count, placements)
    }

    private static func collectPages(
        node: PDFValue,
        inheritedResources: [String: PDFValue],
        in graph: PDFObjectGraph,
        into out: inout [(dict: [String: PDFValue], inheritedResources: [String: PDFValue])],
        depth: Int
    ) {
        guard depth < 32, let dict = graph.resolveDict(node) else { return }
        let mergedRes = mergeResources(
            inherited: inheritedResources,
            local: graph.resolveDict(dict["Resources"]) ?? [:]
        )
        let typeName = dict["Type"]?.nameValue
        if typeName == "Pages", let kids = graph.resolve(dict["Kids"])?.arrayValue {
            for kid in kids {
                collectPages(node: kid, inheritedResources: mergedRes, in: graph, into: &out, depth: depth + 1)
            }
        } else if typeName == "Page" || dict["Contents"] != nil || dict["MediaBox"] != nil {
            out.append((dict, mergedRes))
        }
    }

    private static func mergeResources(
        inherited: [String: PDFValue],
        local: [String: PDFValue]
    ) -> [String: PDFValue] {
        var result = inherited
        for (k, v) in local {
            result[k] = v
        }
        return result
    }

    private static func extractPageContentData(from pageDict: [String: PDFValue], in graph: PDFObjectGraph) -> Data {
        guard let contentsVal = pageDict["Contents"] else { return Data() }
        let resolved = graph.resolve(contentsVal)
        switch resolved {
        case .stream(let dict, let raw):
            return graph.decodeStreamData(dict: dict, rawData: raw) ?? Data()
        case .array(let items):
            var combined = Data()
            for item in items {
                if case .stream(let dict, let raw) = graph.resolve(item),
                   let decoded = graph.decodeStreamData(dict: dict, rawData: raw) {
                    combined.append(decoded)
                    combined.append(0x0A)
                }
            }
            return combined
        default:
            return Data()
        }
    }

    /// Lightweight PDF content-stream scanner tracking `q`, `Q`, `cm`, `Do` (including Form XObjects).
    private static func scanContentStream(
        data: Data,
        resources: [String: PDFValue],
        initialCTM: CGAffineTransform,
        pageNum: Int,
        in graph: PDFObjectGraph,
        placements: inout [Int: PDFImagePlacement],
        depth: Int
    ) {
        guard depth < 10 else { return }
        let xObjectsDict = graph.resolveDict(resources["XObject"]) ?? [:]
        let bytes = [UInt8](data)
        var ctm = initialCTM
        var stack: [CGAffineTransform] = []
        var operands: [ContentToken] = []
        operands.reserveCapacity(16)

        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            // Skip whitespace
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0C || b == 0x00 {
                i += 1
                continue
            }
            // Skip comment
            if b == 0x25 {
                while i < bytes.count && bytes[i] != 0x0A && bytes[i] != 0x0D { i += 1 }
                continue
            }
            // Skip literal string
            if b == 0x28 {
                i += 1
                var pDepth = 1
                while i < bytes.count && pDepth > 0 {
                    if bytes[i] == 0x5C { i += 2; continue }
                    if bytes[i] == 0x28 { pDepth += 1 }
                    else if bytes[i] == 0x29 { pDepth -= 1 }
                    i += 1
                }
                operands.append(.other)
                continue
            }
            // Skip hex string or dict
            if b == 0x3C {
                if i + 1 < bytes.count && bytes[i + 1] == 0x3C {
                    i += 2
                    var dDepth = 1
                    while i + 1 < bytes.count && dDepth > 0 {
                        if bytes[i] == 0x3C && bytes[i + 1] == 0x3C { dDepth += 1; i += 2 }
                        else if bytes[i] == 0x3E && bytes[i + 1] == 0x3E { dDepth -= 1; i += 2 }
                        else { i += 1 }
                    }
                } else {
                    i += 1
                    while i < bytes.count && bytes[i] != 0x3E { i += 1 }
                    if i < bytes.count { i += 1 }
                }
                operands.append(.other)
                continue
            }
            // Skip array
            if b == 0x5B {
                i += 1
                var aDepth = 1
                while i < bytes.count && aDepth > 0 {
                    if bytes[i] == 0x5B { aDepth += 1 }
                    else if bytes[i] == 0x5D { aDepth -= 1 }
                    i += 1
                }
                operands.append(.other)
                continue
            }
            // Name token
            if b == 0x2F {
                i += 1
                let start = i
                while i < bytes.count && !isContentDelimiterOrSpace(bytes[i]) { i += 1 }
                let name = String(bytes: bytes[start..<i], encoding: .ascii) ?? ""
                operands.append(.name(name))
                continue
            }
            // Number or operator
            let start = i
            while i < bytes.count && !isContentDelimiterOrSpace(bytes[i]) { i += 1 }
            guard i > start else { i += 1; continue }
            let token = String(bytes: bytes[start..<i], encoding: .ascii) ?? ""

            if let num = Double(token) {
                operands.append(.number(num))
            } else {
                // Operator!
                switch token {
                case "q":
                    stack.append(ctm)
                case "Q":
                    if let popped = stack.popLast() { ctm = popped }
                case "cm":
                    if operands.count >= 6 {
                        let tail = operands.suffix(6)
                        let nums = tail.compactMap { tok -> Double? in
                            if case .number(let n) = tok { return n }
                            return nil
                        }
                        if nums.count == 6 {
                            let m = CGAffineTransform(
                                a: CGFloat(nums[0]), b: CGFloat(nums[1]),
                                c: CGFloat(nums[2]), d: CGFloat(nums[3]),
                                tx: CGFloat(nums[4]), ty: CGFloat(nums[5])
                            )
                            ctm = m.concatenating(ctm)
                        }
                    }
                case "Do":
                    if case .name(let xName) = operands.last,
                       let refVal = xObjectsDict[xName],
                       let objNum = refVal.refObjectNumber,
                       case .stream(let xDict, let xRaw) = graph.objects[objNum] {
                        let subtype = xDict["Subtype"]?.nameValue
                        if subtype == "Image" {
                            let rw = hypot(Double(ctm.a), Double(ctm.b))
                            let rh = hypot(Double(ctm.c), Double(ctm.d))
                            if rw > 0.1 && rh > 0.1 {
                                var p = placements[objNum] ?? PDFImagePlacement()
                                p.pageIndices.insert(pageNum)
                                p.maxRenderedWidthPt = max(p.maxRenderedWidthPt, rw)
                                p.maxRenderedHeightPt = max(p.maxRenderedHeightPt, rh)
                                p.maxVisualAreaPt2 = max(p.maxVisualAreaPt2, rw * rh)
                                placements[objNum] = p
                            }
                        } else if subtype == "Form",
                                  let formData = graph.decodeStreamData(dict: xDict, rawData: xRaw) {
                            var formCTM = ctm
                            if let matArr = graph.resolve(xDict["Matrix"])?.arrayValue, matArr.count == 6 {
                                let m = matArr.compactMap(\.doubleValue)
                                if m.count == 6 {
                                    let fm = CGAffineTransform(
                                        a: CGFloat(m[0]), b: CGFloat(m[1]),
                                        c: CGFloat(m[2]), d: CGFloat(m[3]),
                                        tx: CGFloat(m[4]), ty: CGFloat(m[5])
                                    )
                                    formCTM = fm.concatenating(ctm)
                                }
                            }
                            let formRes = mergeResources(
                                inherited: resources,
                                local: graph.resolveDict(xDict["Resources"]) ?? [:]
                            )
                            scanContentStream(
                                data: formData,
                                resources: formRes,
                                initialCTM: formCTM,
                                pageNum: pageNum,
                                in: graph,
                                placements: &placements,
                                depth: depth + 1
                            )
                        }
                    }
                case "BI":
                    // Skip inline image until `EI`
                    while i + 2 < bytes.count {
                        if bytes[i] == 0x45 && bytes[i + 1] == 0x49 && isContentDelimiterOrSpace(bytes[i + 2]) {
                            i += 2
                            break
                        }
                        i += 1
                    }
                default:
                    break
                }
                operands.removeAll(keepingCapacity: true)
            }
        }
    }

    private enum ContentToken {
        case number(Double)
        case name(String)
        case other
    }

    @inline(__always)
    private static func isContentDelimiterOrSpace(_ b: UInt8) -> Bool {
        switch b {
        case 0x00, 0x09, 0x0A, 0x0C, 0x0D, 0x20,
             0x28, 0x29, 0x3C, 0x3E, 0x5B, 0x5D, 0x7B, 0x7D, 0x2F, 0x25:
            return true
        default:
            return false
        }
    }

    // MARK: - Full Image Analysis (Decoding & Classification)

    public static func analyzeAllImages(
        in graph: PDFObjectGraph,
        placements: [Int: PDFImagePlacement]
    ) -> [PDFAnalyzedImage] {
        // Identify all /SMask object numbers
        var softMaskSet: Set<Int> = []
        for (_, val) in graph.objects {
            if case .stream(let dict, _) = val,
               dict["Subtype"]?.nameValue == "Image",
               let smRef = dict["SMask"]?.refObjectNumber {
                softMaskSet.insert(smRef)
            }
        }

        let imageObjNums = graph.objects.keys.sorted().filter { num in
            if case .stream(let dict, _) = graph.objects[num] {
                return dict["Subtype"]?.nameValue == "Image"
            }
            return false
        }

        // Parallel analysis across CPU cores for large PDFs
        let results = UnsafeMutablePointer<PDFAnalyzedImage?>.allocate(capacity: max(1, imageObjNums.count))
        results.initialize(repeating: nil, count: max(1, imageObjNums.count))
        defer {
            results.deinitialize(count: max(1, imageObjNums.count))
            results.deallocate()
        }

        DispatchQueue.concurrentPerform(iterations: imageObjNums.count) { idx in
            let objNum = imageObjNums[idx]
            guard case .stream(let dict, let rawData) = graph.objects[objNum] else { return }
            let isSMask = softMaskSet.contains(objNum)
            let placement = placements[objNum] ?? PDFImagePlacement()
            results[idx] = analyzeSingleImage(
                objNum: objNum,
                dict: dict,
                rawData: rawData,
                isSoftMask: isSMask,
                placement: placement,
                in: graph
            )
        }

        var output: [PDFAnalyzedImage] = []
        output.reserveCapacity(imageObjNums.count)
        for idx in 0..<imageObjNums.count {
            if let item = results[idx] {
                output.append(item)
            }
        }
        return output
    }

    private static func analyzeSingleImage(
        objNum: Int,
        dict: [String: PDFValue],
        rawData: Data,
        isSoftMask: Bool,
        placement: PDFImagePlacement,
        in graph: PDFObjectGraph
    ) -> PDFAnalyzedImage? {
        guard let w = graph.resolveInt(dict["Width"]),
              let h = graph.resolveInt(dict["Height"]),
              w > 0 && h > 0 else { return nil }

        let bpc = graph.resolveInt(dict["BitsPerComponent"]) ?? 8
        let filters = graph.extractFilterNames(from: dict)
        let codecLabel = filters.isEmpty ? "Raw" : filters.joined(separator: "+")
        let csInfo = describeColorSpace(dict["ColorSpace"], in: graph)
        let smaskRef = dict["SMask"]?.refObjectNumber
        let hasHardMask = dict["Mask"] != nil || dict["ImageMask"] == .bool(true)

        // Effective DPI (minimum across width/height for conservative quality preservation)
        let effectiveDPI: Double?
        if placement.maxRenderedWidthPt > 1.0 && placement.maxRenderedHeightPt > 1.0 {
            let dpiX = Double(w) / (placement.maxRenderedWidthPt / 72.0)
            let dpiY = Double(h) / (placement.maxRenderedHeightPt / 72.0)
            effectiveDPI = min(dpiX, dpiY)
        } else {
            effectiveDPI = nil
        }

        // Decode pixels into sRGB RGBA8888 (unless exotic/stencil mask)
        let isStencilMask = dict["ImageMask"] == .bool(true)
        let rgba: [UInt8]
        if !isStencilMask && !csInfo.isSpotOrUnsupported {
            rgba = decodeImageToRGBA(dict: dict, rawData: rawData, width: w, height: h, bpc: bpc, filters: filters, csInfo: csInfo, in: graph) ?? []
        } else {
            rgba = []
        }

        if rgba.isEmpty {
            return PDFAnalyzedImage(
                objectNumber: objNum,
                width: w,
                height: h,
                bitsPerComponent: bpc,
                originalBytes: rawData.count,
                originalCodec: codecLabel,
                colorSpaceName: csInfo.label,
                isCMYK: csInfo.isCMYK,
                isIndexed: csInfo.isIndexed,
                isSoftMask: isSoftMask,
                softMaskObjectNumber: smaskRef,
                hasHardMask: hasHardMask,
                imageClass: isSoftMask ? .softMask : .photo,
                exactColorCount: 513,
                isEffectivelyGrayscale: csInfo.components == 1,
                isFullyOpaqueAlpha: false,
                isBinaryAlpha: false,
                placement: placement,
                effectiveDPI: effectiveDPI,
                rgbaPixels: []
            )
        }

        // Classify pixels
        if isSoftMask {
            var allOpaque = true
            var allBinary = true
            let pixelCount = w * h
            for p in 0..<pixelCount {
                let v = rgba[p * 4] // gray replicated into R, G, B
                if v < 254 { allOpaque = false }
                if v > 2 && v < 253 { allBinary = false }
            }
            return PDFAnalyzedImage(
                objectNumber: objNum,
                width: w,
                height: h,
                bitsPerComponent: bpc,
                originalBytes: rawData.count,
                originalCodec: codecLabel,
                colorSpaceName: csInfo.label,
                isCMYK: false,
                isIndexed: false,
                isSoftMask: true,
                softMaskObjectNumber: nil,
                hasHardMask: false,
                imageClass: .softMask,
                exactColorCount: allBinary ? 2 : 256,
                isEffectivelyGrayscale: true,
                isFullyOpaqueAlpha: allOpaque,
                isBinaryAlpha: allBinary,
                placement: placement,
                effectiveDPI: effectiveDPI,
                rgbaPixels: rgba
            )
        }

        let stats = classifyRGBABuffer(rgba, width: w, height: h)
        return PDFAnalyzedImage(
            objectNumber: objNum,
            width: w,
            height: h,
            bitsPerComponent: bpc,
            originalBytes: rawData.count,
            originalCodec: codecLabel,
            colorSpaceName: csInfo.label,
            isCMYK: csInfo.isCMYK,
            isIndexed: csInfo.isIndexed,
            isSoftMask: false,
            softMaskObjectNumber: smaskRef,
            hasHardMask: hasHardMask,
            imageClass: stats.imageClass,
            exactColorCount: stats.exactColorCount,
            isEffectivelyGrayscale: stats.isGrayscale,
            isFullyOpaqueAlpha: false,
            isBinaryAlpha: false,
            placement: placement,
            effectiveDPI: effectiveDPI,
            rgbaPixels: rgba
        )
    }

    // MARK: - Color Space Inspection

    private struct ColorSpaceInfo {
        var label: String
        var components: Int
        var isCMYK: Bool = false
        var isIndexed: Bool = false
        var isSpotOrUnsupported: Bool = false
        var iccData: Data? = nil
        var indexedBaseComponents: Int = 3
        var indexedHival: Int = 255
        var indexedLookup: Data? = nil
    }

    private static func describeColorSpace(_ value: PDFValue?, in graph: PDFObjectGraph) -> ColorSpaceInfo {
        guard let cs = graph.resolve(value) else {
            return ColorSpaceInfo(label: "DeviceGray", components: 1)
        }
        switch cs {
        case .name(let n):
            switch n {
            case "DeviceGray", "G": return ColorSpaceInfo(label: "DeviceGray", components: 1)
            case "DeviceRGB", "RGB": return ColorSpaceInfo(label: "DeviceRGB", components: 3)
            case "DeviceCMYK", "CMYK": return ColorSpaceInfo(label: "DeviceCMYK", components: 4, isCMYK: true)
            default: return ColorSpaceInfo(label: n, components: 3, isSpotOrUnsupported: true)
            }
        case .array(let arr) where !arr.isEmpty:
            let head = graph.resolve(arr[0])?.nameValue ?? ""
            switch head {
            case "ICCBased":
                if arr.count >= 2, case .stream(let iccDict, let iccRaw) = graph.resolve(arr[1]) {
                    let n = graph.resolveInt(iccDict["N"]) ?? 3
                    let decoded = graph.decodeStreamData(dict: iccDict, rawData: iccRaw)
                    let label = n == 4 ? "ICC-CMYK" : (n == 1 ? "ICC-Gray" : "ICC-RGB")
                    return ColorSpaceInfo(label: label, components: n, isCMYK: n == 4, iccData: decoded)
                }
                return ColorSpaceInfo(label: "ICCBased", components: 3)
            case "CalGray":
                return ColorSpaceInfo(label: "CalGray", components: 1)
            case "CalRGB":
                return ColorSpaceInfo(label: "CalRGB", components: 3)
            case "Indexed", "I":
                guard arr.count >= 4 else {
                    return ColorSpaceInfo(label: "Indexed", components: 1, isIndexed: true, isSpotOrUnsupported: true)
                }
                let baseInfo = describeColorSpace(arr[1], in: graph)
                let hival = graph.resolveInt(arr[2]) ?? 255
                let lookup: Data?
                switch graph.resolve(arr[3]) {
                case .string(let d), .hexString(let d):
                    lookup = d
                case .stream(let lDict, let lRaw):
                    lookup = graph.decodeStreamData(dict: lDict, rawData: lRaw)
                default:
                    lookup = nil
                }
                return ColorSpaceInfo(
                    label: "Indexed(\(hival + 1))",
                    components: 1,
                    isCMYK: baseInfo.isCMYK,
                    isIndexed: true,
                    isSpotOrUnsupported: baseInfo.isSpotOrUnsupported || lookup == nil,
                    indexedBaseComponents: baseInfo.components,
                    indexedHival: hival,
                    indexedLookup: lookup
                )
            case "Separation", "DeviceN", "Lab", "Pattern":
                return ColorSpaceInfo(label: head, components: 3, isSpotOrUnsupported: true)
            default:
                return ColorSpaceInfo(label: head, components: 3, isSpotOrUnsupported: true)
            }
        default:
            return ColorSpaceInfo(label: "Unknown", components: 3, isSpotOrUnsupported: true)
        }
    }

    // MARK: - Image Decoding to sRGB RGBA8888

    private static func decodeImageToRGBA(
        dict: [String: PDFValue],
        rawData: Data,
        width: Int,
        height: Int,
        bpc: Int,
        filters: [String],
        csInfo: ColorSpaceInfo,
        in graph: PDFObjectGraph
    ) -> [UInt8]? {
        // 1. JPEG / JPEG 2000 via ImageIO
        if filters == ["DCTDecode"] || filters == ["DCT"] || filters == ["JPXDecode"] {
            guard let src = CGImageSourceCreateWithData(rawData as CFData, nil),
                  let cgImg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                return nil
            }
            return renderCGImageToSRGBRGBA(cgImg, width: width, height: height)
        }

        // 2. Lossless / raw pixel streams
        guard let decoded = graph.decodeStreamData(dict: dict, rawData: rawData) else {
            return nil
        }

        // Indexed palette expansion
        if csInfo.isIndexed, let lookup = csInfo.indexedLookup {
            return decodeIndexedToRGBA(
                indicesData: decoded,
                width: width,
                height: height,
                bpc: bpc,
                baseComponents: csInfo.indexedBaseComponents,
                hival: csInfo.indexedHival,
                lookup: lookup
            )
        }

        // 1-bit Grayscale
        if bpc == 1 && csInfo.components == 1 {
            let rowBytes = (width + 7) / 8
            guard decoded.count >= rowBytes * height else { return nil }
            var out = [UInt8](repeating: 255, count: width * height * 4)
            decoded.withUnsafeBytes { srcRaw in
                let src = srcRaw.bindMemory(to: UInt8.self)
                for y in 0..<height {
                    let rowOff = y * rowBytes
                    for x in 0..<width {
                        let bit = (src[rowOff + (x >> 3)] >> (7 - (x & 7))) & 1
                        let v: UInt8 = bit == 1 ? 255 : 0
                        let o = (y * width + x) * 4
                        out[o] = v; out[o + 1] = v; out[o + 2] = v; out[o + 3] = 255
                    }
                }
            }
            return out
        }

        // 8-bit Gray / RGB / CMYK (with optional ICC profile via CoreGraphics)
        if bpc == 8 {
            let expectedBytes = width * height * csInfo.components
            guard decoded.count >= expectedBytes else { return nil }

            if csInfo.components == 1 {
                var out = [UInt8](repeating: 255, count: width * height * 4)
                decoded.withUnsafeBytes { srcRaw in
                    let src = srcRaw.bindMemory(to: UInt8.self)
                    for i in 0..<(width * height) {
                        let v = src[i]
                        let o = i * 4
                        out[o] = v; out[o + 1] = v; out[o + 2] = v; out[o + 3] = 255
                    }
                }
                return out
            } else if csInfo.components == 3 && csInfo.iccData == nil {
                var out = [UInt8](repeating: 255, count: width * height * 4)
                decoded.withUnsafeBytes { srcRaw in
                    let src = srcRaw.bindMemory(to: UInt8.self)
                    for i in 0..<(width * height) {
                        let s = i * 3
                        let o = i * 4
                        out[o] = src[s]; out[o + 1] = src[s + 1]; out[o + 2] = src[s + 2]; out[o + 3] = 255
                    }
                }
                return out
            } else if csInfo.components == 3 || csInfo.components == 4 {
                // Use CGImage + CGColorSpace (ICC or DeviceCMYK/RGB) for accurate color conversion
                let cgCS: CGColorSpace
                if let icc = csInfo.iccData, let iccCS = CGColorSpace(iccData: icc as CFData) {
                    cgCS = iccCS
                } else if csInfo.components == 4 {
                    cgCS = CGColorSpaceCreateDeviceCMYK()
                } else {
                    cgCS = CGColorSpace(name: CGColorSpace.sRGB)!
                }
                guard let provider = CGDataProvider(data: decoded as CFData),
                      let cgImg = CGImage(
                        width: width,
                        height: height,
                        bitsPerComponent: 8,
                        bitsPerPixel: 8 * csInfo.components,
                        bytesPerRow: width * csInfo.components,
                        space: cgCS,
                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                        provider: provider,
                        decode: nil,
                        shouldInterpolate: true,
                        intent: .defaultIntent
                      ) else { return nil }
                return renderCGImageToSRGBRGBA(cgImg, width: width, height: height)
            }
        }
        return nil
    }

    private static func decodeIndexedToRGBA(
        indicesData: Data,
        width: Int,
        height: Int,
        bpc: Int,
        baseComponents: Int,
        hival: Int,
        lookup: Data
    ) -> [UInt8]? {
        guard bpc == 8 || bpc == 4 || bpc == 2 || bpc == 1 else { return nil }
        let pixelsPerByte = 8 / bpc
        let rowBytes = (width + pixelsPerByte - 1) / pixelsPerByte
        guard indicesData.count >= rowBytes * height else { return nil }
        let mask = UInt8((1 << bpc) - 1)

        var out = [UInt8](repeating: 255, count: width * height * 4)
        let lut = [UInt8](lookup)
        indicesData.withUnsafeBytes { srcRaw in
            let src = srcRaw.bindMemory(to: UInt8.self)
            for y in 0..<height {
                let rOff = y * rowBytes
                for x in 0..<width {
                    let byte = src[rOff + (x / pixelsPerByte)]
                    let shift = 8 - bpc - ((x % pixelsPerByte) * bpc)
                    let idx = min(hival, Int((byte >> shift) & mask))
                    let o = (y * width + x) * 4
                    if baseComponents == 3 && idx * 3 + 2 < lut.count {
                        out[o] = lut[idx * 3]
                        out[o + 1] = lut[idx * 3 + 1]
                        out[o + 2] = lut[idx * 3 + 2]
                    } else if baseComponents == 1 && idx < lut.count {
                        let g = lut[idx]
                        out[o] = g; out[o + 1] = g; out[o + 2] = g
                    } else if baseComponents == 4 && idx * 4 + 3 < lut.count {
                        let c = Double(lut[idx * 4]) / 255.0
                        let m = Double(lut[idx * 4 + 1]) / 255.0
                        let yv = Double(lut[idx * 4 + 2]) / 255.0
                        let k = Double(lut[idx * 4 + 3]) / 255.0
                        out[o] = UInt8(max(0, min(255, round((1.0 - c) * (1.0 - k) * 255.0))))
                        out[o + 1] = UInt8(max(0, min(255, round((1.0 - m) * (1.0 - k) * 255.0))))
                        out[o + 2] = UInt8(max(0, min(255, round((1.0 - yv) * (1.0 - k) * 255.0))))
                    }
                    out[o + 3] = 255
                }
            }
        }
        return out
    }

    public static func renderCGImageToSRGBRGBA(_ cgImage: CGImage, width: Int, height: Int) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: width * height * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ok = out.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(
                data: buf.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? out : nil
    }

    // MARK: - Content Classification

    private struct ClassificationResult {
        var imageClass: PDFImageClass
        var exactColorCount: Int
        var isGrayscale: Bool
    }

    private static func classifyRGBABuffer(_ rgba: [UInt8], width: Int, height: Int) -> ClassificationResult {
        let totalPixels = width * height
        guard totalPixels > 0 else {
            return ClassificationResult(imageClass: .photo, exactColorCount: 513, isGrayscale: false)
        }

        // Sample stride for fast analysis on huge images (always check at least ~65k pixels)
        let strideStep = max(1, Int(sqrt(Double(totalPixels) / 65_536.0)))
        var exactColors: Set<UInt32> = []
        exactColors.reserveCapacity(520)
        var quantizedColors: Set<UInt32> = []
        quantizedColors.reserveCapacity(520)

        var sampledCount = 0
        var grayPixels = 0
        var flatNeighbors = 0
        var darkPixels = 0
        var brightPixels = 0

        for y in Swift.stride(from: 0, to: height, by: strideStep) {
            for x in Swift.stride(from: 0, to: width, by: strideStep) {
                let o = (y * width + x) * 4
                let r = rgba[o]
                let g = rgba[o + 1]
                let b = rgba[o + 2]
                sampledCount += 1

                let chroma = max(abs(Int(r) - Int(g)), max(abs(Int(g) - Int(b)), abs(Int(r) - Int(b))))
                if chroma <= 6 {
                    grayPixels += 1
                }

                let lum = (Int(r) * 77 + Int(g) * 150 + Int(b) * 29) >> 8
                if lum <= 75 { darkPixels += 1 }
                else if lum >= 190 { brightPixels += 1 }

                if exactColors.count <= 512 {
                    let key = (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
                    exactColors.insert(key)
                }
                if quantizedColors.count <= 512 {
                    let qKey = (UInt32(r >> 2) << 12) | (UInt32(g >> 2) << 6) | UInt32(b >> 2)
                    quantizedColors.insert(qKey)
                }

                if x >= strideStep {
                    let po = (y * width + (x - strideStep)) * 4
                    let diff = abs(Int(r) - Int(rgba[po])) + abs(Int(g) - Int(rgba[po + 1])) + abs(Int(b) - Int(rgba[po + 2]))
                    if diff <= 3 { flatNeighbors += 1 }
                }
            }
        }

        let denom = Double(max(1, sampledCount))
        let isGray = Double(grayPixels) / denom >= 0.992
        let flatRatio = Double(flatNeighbors) / denom
        let bimodalRatio = Double(darkPixels + brightPixels) / denom

        if isGray {
            // Bimodal text/line-art scan (e.g. black ink on white paper)
            if bimodalRatio >= 0.88 && darkPixels > 0 && brightPixels > 0 && exactColors.count <= 256 {
                return ClassificationResult(imageClass: .monochromeScan, exactColorCount: exactColors.count, isGrayscale: true)
            }
            if exactColors.count <= 32 && flatRatio >= 0.60 {
                return ClassificationResult(imageClass: .monochromeScan, exactColorCount: exactColors.count, isGrayscale: true)
            }
            return ClassificationResult(imageClass: .grayscalePhoto, exactColorCount: exactColors.count, isGrayscale: true)
        }

        // Exact palette <= 256 colors -> lossless Graphic / Logo / Diagram
        if exactColors.count <= 256 {
            return ClassificationResult(imageClass: .graphic, exactColorCount: exactColors.count, isGrayscale: false)
        }

        // Screenshot / UI / Vector diagram with anti-aliasing: few quantized colors + high flatness
        if quantizedColors.count <= 300 && flatRatio >= 0.65 {
            return ClassificationResult(imageClass: .graphic, exactColorCount: exactColors.count, isGrayscale: false)
        }

        return ClassificationResult(imageClass: .photo, exactColorCount: exactColors.count, isGrayscale: false)
    }

    // MARK: - Fast Perceptual SSIM (8×8 Windowed Luminance SSIM)

    /// Computes perceptual SSIM in `[0, 1]` between reference RGBA and candidate RGBA (automatically scaled to common size ≤ 384 px).
    public static func computeSSIM(
        refRGBA: [UInt8], refW: Int, refH: Int,
        candRGBA: [UInt8], candW: Int, candH: Int
    ) -> Double {
        guard !refRGBA.isEmpty && !candRGBA.isEmpty && refW > 0 && refH > 0 && candW > 0 && candH > 0 else {
            return 1.0
        }
        let maxSide = 384
        let evalW: Int
        let evalH: Int
        if max(refW, refH) > maxSide {
            let scale = Double(maxSide) / Double(max(refW, refH))
            evalW = max(8, Int(round(Double(refW) * scale)))
            evalH = max(8, Int(round(Double(refH) * scale)))
        } else {
            evalW = refW
            evalH = refH
        }

        let refEval = (refW == evalW && refH == evalH)
            ? refRGBA
            : (resampleRGBA(refRGBA, srcW: refW, srcH: refH, dstW: evalW, dstH: evalH) ?? refRGBA)
        let candEval = (candW == evalW && candH == evalH)
            ? candRGBA
            : (resampleRGBA(candRGBA, srcW: candW, srcH: candH, dstW: evalW, dstH: evalH) ?? candRGBA)

        guard refEval.count >= evalW * evalH * 4, candEval.count >= evalW * evalH * 4 else { return 1.0 }

        // Extract luminance planes
        let count = evalW * evalH
        var yRef = [Double](repeating: 0, count: count)
        var yCand = [Double](repeating: 0, count: count)
        for i in 0..<count {
            let o = i * 4
            yRef[i] = 0.299 * Double(refEval[o]) + 0.587 * Double(refEval[o + 1]) + 0.114 * Double(refEval[o + 2])
            yCand[i] = 0.299 * Double(candEval[o]) + 0.587 * Double(candEval[o + 1]) + 0.114 * Double(candEval[o + 2])
        }

        // 8x8 block SSIM (Wang et al. 2004)
        let c1 = (0.01 * 255.0) * (0.01 * 255.0)
        let c2 = (0.03 * 255.0) * (0.03 * 255.0)
        let block = 8
        var ssimSum = 0.0
        var blockCount = 0

        for by in Swift.stride(from: 0, to: evalH, by: block) {
            let bh = min(block, evalH - by)
            for bx in Swift.stride(from: 0, to: evalW, by: block) {
                let bw = min(block, evalW - bx)
                let n = Double(bw * bh)
                var sumX = 0.0, sumY = 0.0
                for dy in 0..<bh {
                    let row = (by + dy) * evalW + bx
                    for dx in 0..<bw {
                        sumX += yRef[row + dx]
                        sumY += yCand[row + dx]
                    }
                }
                let muX = sumX / n
                let muY = sumY / n
                var varX = 0.0, varY = 0.0, covXY = 0.0
                for dy in 0..<bh {
                    let row = (by + dy) * evalW + bx
                    for dx in 0..<bw {
                        let dxv = yRef[row + dx] - muX
                        let dyv = yCand[row + dx] - muY
                        varX += dxv * dxv
                        varY += dyv * dyv
                        covXY += dxv * dyv
                    }
                }
                varX /= n
                varY /= n
                covXY /= n

                let num = (2.0 * muX * muY + c1) * (2.0 * covXY + c2)
                let den = (muX * muX + muY * muY + c1) * (varX + varY + c2)
                ssimSum += (den > 0 ? num / den : 1.0)
                blockCount += 1
            }
        }
        return max(0.0, min(1.0, blockCount > 0 ? ssimSum / Double(blockCount) : 1.0))
    }

    // MARK: - High-Quality vImage Lanczos Resampling

    public static func resampleRGBA(
        _ srcRGBA: [UInt8],
        srcW: Int,
        srcH: Int,
        dstW: Int,
        dstH: Int
    ) -> [UInt8]? {
        guard srcW > 0, srcH > 0, dstW > 0, dstH > 0, srcRGBA.count >= srcW * srcH * 4 else { return nil }
        if srcW == dstW && srcH == dstH { return srcRGBA }

        var dst = [UInt8](repeating: 0, count: dstW * dstH * 4)
        let err: vImage_Error = srcRGBA.withUnsafeBytes { srcPtr in
            dst.withUnsafeMutableBytes { dstPtr in
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcPtr.baseAddress!),
                    height: vImagePixelCount(srcH),
                    width: vImagePixelCount(srcW),
                    rowBytes: srcW * 4
                )
                var dstBuf = vImage_Buffer(
                    data: dstPtr.baseAddress!,
                    height: vImagePixelCount(dstH),
                    width: vImagePixelCount(dstW),
                    rowBytes: dstW * 4
                )
                return vImageScale_ARGB8888(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }
        return err == kvImageNoError ? dst : nil
    }

    /// Encodes an RGBA8888 buffer as PNG Data for UI Before/After previews (max 512 px side).
    public static func makePreviewPNG(rgba: [UInt8], width: Int, height: Int, maxSide: Int = 512) -> Data? {
        guard !rgba.isEmpty, width > 0, height > 0 else { return nil }
        let outW: Int
        let outH: Int
        let pixels: [UInt8]
        if max(width, height) > maxSide {
            let s = Double(maxSide) / Double(max(width, height))
            outW = max(1, Int(round(Double(width) * s)))
            outH = max(1, Int(round(Double(height) * s)))
            pixels = resampleRGBA(rgba, srcW: width, srcH: height, dstW: outW, dstH: outH) ?? rgba
        } else {
            outW = width
            outH = height
            pixels = rgba
        }
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cgImg = CGImage(
                width: outW,
                height: outH,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: outW * 4,
                space: cs,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else { return nil }
        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(outData as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImg, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return outData as Data
    }
}
