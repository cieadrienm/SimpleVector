import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Zero-dependency SVG 1.1 / 2.0 parser and serializer for `SimpleVectorCore`.
public enum SVGCodec {

    // MARK: - Import SVG

    public static func importSVG(data: Data, title: String = "Document SVG", fileURL: URL? = nil) throws -> VectorDocument {
        guard let xmlString = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw NSError(domain: "SVGCodec", code: 1, userInfo: [
                NSLocalizedDescriptionKey: L("Encodage SVG non reconnu.", "Unrecognized SVG encoding.")
            ])
        }
        return try importSVG(string: xmlString, title: title, fileURL: fileURL)
    }

    public static func importSVG(string: String, title: String = "Document SVG", fileURL: URL? = nil) throws -> VectorDocument {
        let parserDelegate = SVGXMLParserDelegate(defaultTitle: title)
        let parser = XMLParser(data: Data(string.utf8))
        parser.delegate = parserDelegate
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        let parsedOK = parser.parse()
        if !parsedOK, !parserDelegate.sawSVGElement {
            let reason = parser.parserError?.localizedDescription ?? L("XML invalide.", "Invalid XML.")
            throw NSError(domain: "SVGCodec", code: 2, userInfo: [
                NSLocalizedDescriptionKey: L("Fichier SVG invalide : \(reason)", "Invalid SVG file: \(reason)")
            ])
        }

        let pages = parserDelegate.buildPages()
        return VectorDocument(
            title: title,
            sourceFormat: .svg,
            fileURL: fileURL,
            pages: pages.isEmpty ? [VectorPage(title: "Page 1")] : pages
        )
    }

    // MARK: - Export SVG

    public static func exportSVG(document: VectorDocument, pageIndex: Int? = nil) -> String {
        if let idx = pageIndex, document.pages.indices.contains(idx) {
            return serializeSinglePageSVG(document.pages[idx], documentTitle: document.title)
        }
        if document.pages.count == 1, let first = document.pages.first {
            return serializeSinglePageSVG(first, documentTitle: document.title)
        }
        return serializeMultiPageSVG(document)
    }

    private static func serializeSinglePageSVG(_ page: VectorPage, documentTitle: String) -> String {
        let w = formatNum(page.width)
        let h = formatNum(page.height)
        var lines: [String] = []
        lines.append("<?xml version=\"1.0\" encoding=\"UTF-8\"?>")
        lines.append("<svg xmlns=\"http://www.w3.org/2000/svg\" version=\"1.1\" width=\"\(w)\" height=\"\(h)\" viewBox=\"0 0 \(w) \(h)\">")
        lines.append("  <title>\(escapeXML(documentTitle)) — \(escapeXML(page.title))</title>")
        lines.append("  <rect width=\"\(w)\" height=\"\(h)\" fill=\"\(escapeXML(page.backgroundColorHex))\" data-role=\"page-background\"/>")
        lines.append(contentsOf: serializeElements(page.elements.filter(\.visible), indent: "  "))
        lines.append("</svg>")
        return lines.joined(separator: "\n") + "\n"
    }

    private static func serializeMultiPageSVG(_ document: VectorDocument) -> String {
        let maxW = document.pages.map(\.width).max() ?? 595.28
        let gap = 32.0
        let totalH = document.pages.reduce(0.0) { $0 + $1.height } + Double(max(0, document.pages.count - 1)) * gap
        let wStr = formatNum(maxW)
        let hStr = formatNum(totalH)

        var lines: [String] = []
        lines.append("<?xml version=\"1.0\" encoding=\"UTF-8\"?>")
        lines.append("<svg xmlns=\"http://www.w3.org/2000/svg\" version=\"1.1\" width=\"\(wStr)\" height=\"\(hStr)\" viewBox=\"0 0 \(wStr) \(hStr)\" data-multipage=\"true\">")
        lines.append("  <title>\(escapeXML(document.title))</title>")

        var yOffset = 0.0
        for (idx, page) in document.pages.enumerated() {
            let pw = formatNum(page.width)
            let ph = formatNum(page.height)
            let yOffStr = formatNum(yOffset)
            lines.append("  <g id=\"page-\(idx + 1)\" data-page-index=\"\(idx + 1)\" data-page-title=\"\(escapeXML(page.title))\" data-page-width=\"\(pw)\" data-page-height=\"\(ph)\" transform=\"translate(0, \(yOffStr))\">")
            lines.append("    <rect width=\"\(pw)\" height=\"\(ph)\" fill=\"\(escapeXML(page.backgroundColorHex))\" data-role=\"page-background\"/>")
            lines.append(contentsOf: serializeElements(page.elements.filter(\.visible), indent: "    "))
            lines.append("  </g>")
            yOffset += page.height + gap
        }
        lines.append("</svg>")
        return lines.joined(separator: "\n") + "\n"
    }

    private static func serializeElements(_ elements: [VectorElement], indent: String) -> [String] {
        var lines: [String] = []
        var activeClip: VectorRect? = nil

        func closeActiveClipIfNeeded() {
            if activeClip != nil {
                lines.append("\(indent)</svg>")
                activeClip = nil
            }
        }

        for element in elements {
            if element.clipRect != activeClip {
                closeActiveClipIfNeeded()
                if let clip = element.clipRect {
                    let cx = formatNum(clip.x)
                    let cy = formatNum(clip.y)
                    let cw = formatNum(clip.width)
                    let ch = formatNum(clip.height)
                    lines.append("\(indent)<svg x=\"\(cx)\" y=\"\(cy)\" width=\"\(cw)\" height=\"\(ch)\" viewBox=\"\(cx) \(cy) \(cw) \(ch)\" overflow=\"hidden\">")
                    activeClip = clip
                }
            }
            let childIndent = activeClip != nil ? indent + "  " : indent
            lines.append(contentsOf: serializeElement(element, indent: childIndent))
        }
        closeActiveClipIfNeeded()
        return lines
    }

    private static func serializeElement(_ el: VectorElement, indent: String) -> [String] {
        let f = el.frame
        let rotAttr: String
        if abs(el.rotationDegrees) > 0.01 {
            let cx = formatNum(f.midX)
            let cy = formatNum(f.midY)
            rotAttr = " transform=\"rotate(\(formatNum(el.rotationDegrees)) \(cx) \(cy))\""
        } else {
            rotAttr = ""
        }
        let opacityAttr = el.style.opacity < 0.999 ? " opacity=\"\(formatNum(el.style.opacity))\"" : ""
        let dashAttr = el.style.dashed ? " stroke-dasharray=\"6,4\"" : ""
        let strokeAttr = el.style.strokeColorHex ?? "none"
        let fillAttr = el.style.fillColorHex ?? "none"
        let swAttr = formatNum(el.style.strokeWidth)

        switch el.kind {
        case .shape(let s):
            switch s.shapeType {
            case .rectangle:
                return ["\(indent)<rect x=\"\(formatNum(f.x))\" y=\"\(formatNum(f.y))\" width=\"\(formatNum(f.width))\" height=\"\(formatNum(f.height))\" fill=\"\(fillAttr)\" stroke=\"\(strokeAttr)\" stroke-width=\"\(swAttr)\"\(dashAttr)\(opacityAttr)\(rotAttr)/>"]
            case .roundedRectangle:
                let r = formatNum(s.cornerRadius)
                return ["\(indent)<rect x=\"\(formatNum(f.x))\" y=\"\(formatNum(f.y))\" width=\"\(formatNum(f.width))\" height=\"\(formatNum(f.height))\" rx=\"\(r)\" ry=\"\(r)\" fill=\"\(fillAttr)\" stroke=\"\(strokeAttr)\" stroke-width=\"\(swAttr)\"\(dashAttr)\(opacityAttr)\(rotAttr)/>"]
            case .ellipse:
                return ["\(indent)<ellipse cx=\"\(formatNum(f.midX))\" cy=\"\(formatNum(f.midY))\" rx=\"\(formatNum(f.width * 0.5))\" ry=\"\(formatNum(f.height * 0.5))\" fill=\"\(fillAttr)\" stroke=\"\(strokeAttr)\" stroke-width=\"\(swAttr)\"\(dashAttr)\(opacityAttr)\(rotAttr)/>"]
            case .line, .arrow:
                var out: [String] = []
                out.append("\(indent)<line x1=\"\(formatNum(f.minX))\" y1=\"\(formatNum(f.maxY))\" x2=\"\(formatNum(f.maxX))\" y2=\"\(formatNum(f.minY))\" stroke=\"\(strokeAttr)\" stroke-width=\"\(swAttr)\" stroke-linecap=\"round\"\(dashAttr)\(opacityAttr)\(rotAttr)/>")
                if s.endArrow || s.shapeType == .arrow {
                    let head = arrowHeadSVGPoints(from: VectorPoint(x: f.minX, y: f.maxY), to: VectorPoint(x: f.maxX, y: f.minY), length: max(8, el.style.strokeWidth * 4.2))
                    out.append("\(indent)<polygon points=\"\(head)\" fill=\"\(strokeAttr)\"\(opacityAttr)\(rotAttr)/>")
                }
                return out
            case .diamond:
                let pts = "\(formatNum(f.midX)),\(formatNum(f.minY)) \(formatNum(f.maxX)),\(formatNum(f.midY)) \(formatNum(f.midX)),\(formatNum(f.maxY)) \(formatNum(f.minX)),\(formatNum(f.midY))"
                return ["\(indent)<polygon points=\"\(pts)\" fill=\"\(fillAttr)\" stroke=\"\(strokeAttr)\" stroke-width=\"\(swAttr)\"\(dashAttr)\(opacityAttr)\(rotAttr)/>"]
            }

        case .path(let p):
            var dParts: [String] = []
            for sub in p.subpaths where !sub.points.isEmpty {
                let first = el.denormalize(sub.points[0])
                dParts.append("M \(formatNum(first.x)) \(formatNum(first.y))")
                for pt in sub.points.dropFirst() {
                    let dp = el.denormalize(pt)
                    dParts.append("L \(formatNum(dp.x)) \(formatNum(dp.y))")
                }
                if sub.isClosed { dParts.append("Z") }
            }
            let d = dParts.joined(separator: " ")
            return ["\(indent)<path d=\"\(d)\" fill=\"\(fillAttr)\" stroke=\"\(strokeAttr)\" stroke-width=\"\(swAttr)\" stroke-linecap=\"round\" stroke-linejoin=\"round\"\(dashAttr)\(opacityAttr)\(rotAttr)/>"]

        case .signature(let sig):
            var out: [String] = []
            out.append("\(indent)<g data-role=\"signature\" data-signer=\"\(escapeXML(sig.signerName))\"\(opacityAttr)\(rotAttr)>")
            if let assetData = sig.assetData,
               let b64 = pngBase64ForAsset(data: assetData, ext: sig.assetExtension, removeWhiteBackground: sig.removeWhiteBackground) {
                out.append("\(indent)  <image x=\"\(formatNum(f.x))\" y=\"\(formatNum(f.y))\" width=\"\(formatNum(f.width))\" height=\"\(formatNum(f.height))\" href=\"data:image/png;base64,\(b64)\"/>")
            } else {
                for stroke in sig.strokes where !stroke.isEmpty {
                    var dParts: [String] = []
                    let first = el.denormalize(stroke[0])
                    dParts.append("M \(formatNum(first.x)) \(formatNum(first.y))")
                    for pt in stroke.dropFirst() {
                        let dp = el.denormalize(pt)
                        dParts.append("L \(formatNum(dp.x)) \(formatNum(dp.y))")
                    }
                    out.append("\(indent)  <path d=\"\(dParts.joined(separator: " "))\" fill=\"none\" stroke=\"\(strokeAttr)\" stroke-width=\"\(swAttr)\" stroke-linecap=\"round\" stroke-linejoin=\"round\"/>")
                }
                let meta = [sig.signerName, sig.caption, sig.dateLabel].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                if !meta.isEmpty {
                    out.append("\(indent)  <text x=\"\(formatNum(f.x + 4))\" y=\"\(formatNum(f.maxY - 2))\" font-family=\"Helvetica Neue\" font-size=\"9\" fill=\"\(strokeAttr)\">\(escapeXML(meta))</text>")
                }
            }
            out.append("\(indent)</g>")
            return out

        case .text(let t):
            let textColor = el.style.fillColorHex ?? el.style.strokeColorHex ?? "#111317"
            let weightAttr = t.isBold ? " font-weight=\"bold\"" : ""
            let styleAttr = t.isItalic ? " font-style=\"italic\"" : ""
            let anchorAttr: String
            let baseX: Double
            switch t.alignment {
            case .left:
                anchorAttr = "start"
                baseX = f.minX
            case .center:
                anchorAttr = "middle"
                baseX = f.midX
            case .right:
                anchorAttr = "end"
                baseX = f.maxX
            }
            let lines = t.text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            var out: [String] = []
            let firstY = f.minY + t.fontSize
            if lines.count <= 1 {
                out.append("\(indent)<text x=\"\(formatNum(baseX))\" y=\"\(formatNum(firstY))\" font-family=\"\(escapeXML(t.fontFamily))\" font-size=\"\(formatNum(t.fontSize))\"\(weightAttr)\(styleAttr) text-anchor=\"\(anchorAttr)\" fill=\"\(textColor)\"\(opacityAttr)\(rotAttr)>\(escapeXML(t.text))</text>")
            } else {
                out.append("\(indent)<text x=\"\(formatNum(baseX))\" y=\"\(formatNum(firstY))\" font-family=\"\(escapeXML(t.fontFamily))\" font-size=\"\(formatNum(t.fontSize))\"\(weightAttr)\(styleAttr) text-anchor=\"\(anchorAttr)\" fill=\"\(textColor)\"\(opacityAttr)\(rotAttr)>")
                for (i, line) in lines.enumerated() {
                    let dy = i == 0 ? "0" : formatNum(t.fontSize * 1.28)
                    out.append("\(indent)  <tspan x=\"\(formatNum(baseX))\" dy=\"\(dy)\">\(escapeXML(line))</tspan>")
                }
                out.append("\(indent)</text>")
            }
            return out

        case .stamp(let st):
            let color = el.style.strokeColorHex ?? st.stampKind.defaultColorHex
            var out: [String] = []
            out.append("\(indent)<g data-role=\"stamp\" data-kind=\"\(st.stampKind.rawValue)\"\(opacityAttr)\(rotAttr)>")
            if let assetData = st.assetData,
               let b64 = pngBase64ForAsset(data: assetData, ext: st.assetExtension, removeWhiteBackground: st.removeWhiteBackground) {
                out.append("\(indent)  <image x=\"\(formatNum(f.x))\" y=\"\(formatNum(f.y))\" width=\"\(formatNum(f.width))\" height=\"\(formatNum(f.height))\" href=\"data:image/png;base64,\(b64)\"/>")
            } else {
                out.append("\(indent)  <rect x=\"\(formatNum(f.x))\" y=\"\(formatNum(f.y))\" width=\"\(formatNum(f.width))\" height=\"\(formatNum(f.height))\" rx=\"6\" ry=\"6\" fill=\"\(color)\" fill-opacity=\"0.10\" stroke=\"\(color)\" stroke-width=\"2.2\"/>")
                out.append("\(indent)  <rect x=\"\(formatNum(f.x + 3))\" y=\"\(formatNum(f.y + 3))\" width=\"\(formatNum(max(2, f.width - 6)))\" height=\"\(formatNum(max(2, f.height - 6)))\" rx=\"4\" ry=\"4\" fill=\"none\" stroke=\"\(color)\" stroke-width=\"0.9\"/>")
                out.append("\(indent)  <text x=\"\(formatNum(f.midX))\" y=\"\(formatNum(f.y + f.height * 0.48))\" font-family=\"Helvetica Neue\" font-size=\"13\" font-weight=\"bold\" text-anchor=\"middle\" fill=\"\(color)\">\(escapeXML(st.title))</text>")
                if !st.subtitle.isEmpty {
                    out.append("\(indent)  <text x=\"\(formatNum(f.midX))\" y=\"\(formatNum(f.y + f.height * 0.78))\" font-family=\"Helvetica Neue\" font-size=\"8.5\" text-anchor=\"middle\" fill=\"\(color)\">\(escapeXML(st.subtitle))</text>")
                }
            }
            out.append("\(indent)</g>")
            return out
        }
    }

    private static func pngBase64ForAsset(data: Data, ext: String?, removeWhiteBackground: Bool) -> String? {
        guard let cgImg = AssetImageCodec.renderCGImage(
            from: data,
            ext: ext,
            targetMaxDimension: 800,
            removeWhiteBackground: removeWhiteBackground
        ) else { return nil }
        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(outData as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImg, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (outData as Data).base64EncodedString()
    }

    private static func arrowHeadSVGPoints(from p0: VectorPoint, to p1: VectorPoint, length: Double) -> String {
        let angle = atan2(p1.y - p0.y, p1.x - p0.x)
        let wing = Double.pi / 6.5
        let left = VectorPoint(
            x: p1.x - length * cos(angle - wing),
            y: p1.y - length * sin(angle - wing)
        )
        let right = VectorPoint(
            x: p1.x - length * cos(angle + wing),
            y: p1.y - length * sin(angle + wing)
        )
        return "\(formatNum(p1.x)),\(formatNum(p1.y)) \(formatNum(left.x)),\(formatNum(left.y)) \(formatNum(right.x)),\(formatNum(right.y))"
    }

    public static func formatNum(_ v: Double) -> String {
        guard v.isFinite else { return "0" }
        if abs(v.rounded() - v) < 0.005 {
            return "\(Int(v.rounded()))"
        }
        return String(format: "%.2f", v)
    }

    public static func escapeXML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
         .replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: - SVG Path `d` Tokenizer & Evaluator

    public static func parsePathData(_ d: String, offset: VectorPoint = .zero, scale: VectorPoint = VectorPoint(x: 1, y: 1)) -> [VectorSubpath] {
        let t = CGAffineTransform(a: CGFloat(scale.x), b: 0, c: 0, d: CGFloat(scale.y), tx: CGFloat(offset.x), ty: CGFloat(offset.y))
        return parsePathData(d, transform: t)
    }

    public static func parsePathData(_ d: String, transform: CGAffineTransform) -> [VectorSubpath] {
        let tokens = tokenizePathD(d)
        var subpaths: [VectorSubpath] = []
        var currentPoints: [VectorPoint] = []
        var cur = VectorPoint.zero
        var startPt = VectorPoint.zero
        var lastCubicControl: VectorPoint? = nil
        var lastQuadControl: VectorPoint? = nil
        var idx = 0
        var currentCmd: Character = "M"

        func tx(_ p: VectorPoint) -> VectorPoint {
            let mapped = CGPoint(x: p.x, y: p.y).applying(transform)
            return VectorPoint(x: Double(mapped.x), y: Double(mapped.y))
        }

        func nextDouble() -> Double? {
            guard idx < tokens.count, let v = Double(tokens[idx]), v.isFinite else { return nil }
            idx += 1
            return v
        }

        while idx < tokens.count {
            let token = tokens[idx]
            if token.count == 1, let ch = token.first, ch.isLetter {
                currentCmd = ch
                idx += 1
                if currentCmd == "Z" || currentCmd == "z" {
                    if !currentPoints.isEmpty {
                        subpaths.append(VectorSubpath(points: currentPoints, isClosed: true))
                        currentPoints.removeAll()
                    }
                    cur = startPt
                    lastCubicControl = nil
                    lastQuadControl = nil
                    continue
                }
            }

            switch currentCmd {
            case "M":
                guard let x = nextDouble(), let y = nextDouble() else { idx += 1; break }
                if !currentPoints.isEmpty {
                    subpaths.append(VectorSubpath(points: currentPoints, isClosed: false))
                    currentPoints.removeAll()
                }
                cur = VectorPoint(x: x, y: y)
                startPt = cur
                currentPoints.append(tx(cur))
                currentCmd = "L"
                lastCubicControl = nil
                lastQuadControl = nil
            case "m":
                guard let dx = nextDouble(), let dy = nextDouble() else { idx += 1; break }
                if !currentPoints.isEmpty {
                    subpaths.append(VectorSubpath(points: currentPoints, isClosed: false))
                    currentPoints.removeAll()
                }
                cur = VectorPoint(x: cur.x + dx, y: cur.y + dy)
                startPt = cur
                currentPoints.append(tx(cur))
                currentCmd = "l"
                lastCubicControl = nil
                lastQuadControl = nil
            case "L":
                guard let x = nextDouble(), let y = nextDouble() else { idx += 1; break }
                cur = VectorPoint(x: x, y: y)
                currentPoints.append(tx(cur))
                lastCubicControl = nil
                lastQuadControl = nil
            case "l":
                guard let dx = nextDouble(), let dy = nextDouble() else { idx += 1; break }
                cur = VectorPoint(x: cur.x + dx, y: cur.y + dy)
                currentPoints.append(tx(cur))
                lastCubicControl = nil
                lastQuadControl = nil
            case "H":
                guard let x = nextDouble() else { idx += 1; break }
                cur = VectorPoint(x: x, y: cur.y)
                currentPoints.append(tx(cur))
                lastCubicControl = nil
                lastQuadControl = nil
            case "h":
                guard let dx = nextDouble() else { idx += 1; break }
                cur = VectorPoint(x: cur.x + dx, y: cur.y)
                currentPoints.append(tx(cur))
                lastCubicControl = nil
                lastQuadControl = nil
            case "V":
                guard let y = nextDouble() else { idx += 1; break }
                cur = VectorPoint(x: cur.x, y: y)
                currentPoints.append(tx(cur))
                lastCubicControl = nil
                lastQuadControl = nil
            case "v":
                guard let dy = nextDouble() else { idx += 1; break }
                cur = VectorPoint(x: cur.x, y: cur.y + dy)
                currentPoints.append(tx(cur))
                lastCubicControl = nil
                lastQuadControl = nil
            case "C", "c":
                let rel = (currentCmd == "c")
                guard let x1 = nextDouble(), let y1 = nextDouble(),
                      let x2 = nextDouble(), let y2 = nextDouble(),
                      let x = nextDouble(), let y = nextDouble() else { idx += 1; break }
                let c1 = rel ? VectorPoint(x: cur.x + x1, y: cur.y + y1) : VectorPoint(x: x1, y: y1)
                let c2 = rel ? VectorPoint(x: cur.x + x2, y: cur.y + y2) : VectorPoint(x: x2, y: y2)
                let end = rel ? VectorPoint(x: cur.x + x, y: cur.y + y) : VectorPoint(x: x, y: y)
                sampleCubic(from: cur, c1: c1, c2: c2, to: end, steps: 10).forEach { currentPoints.append(tx($0)) }
                cur = end
                lastCubicControl = c2
                lastQuadControl = nil
            case "S", "s":
                let rel = (currentCmd == "s")
                guard let x2 = nextDouble(), let y2 = nextDouble(),
                      let x = nextDouble(), let y = nextDouble() else { idx += 1; break }
                let c1: VectorPoint
                if let lc = lastCubicControl {
                    c1 = VectorPoint(x: 2 * cur.x - lc.x, y: 2 * cur.y - lc.y)
                } else {
                    c1 = cur
                }
                let c2 = rel ? VectorPoint(x: cur.x + x2, y: cur.y + y2) : VectorPoint(x: x2, y: y2)
                let end = rel ? VectorPoint(x: cur.x + x, y: cur.y + y) : VectorPoint(x: x, y: y)
                sampleCubic(from: cur, c1: c1, c2: c2, to: end, steps: 10).forEach { currentPoints.append(tx($0)) }
                cur = end
                lastCubicControl = c2
                lastQuadControl = nil
            case "Q", "q":
                let rel = (currentCmd == "q")
                guard let x1 = nextDouble(), let y1 = nextDouble(),
                      let x = nextDouble(), let y = nextDouble() else { idx += 1; break }
                let c1 = rel ? VectorPoint(x: cur.x + x1, y: cur.y + y1) : VectorPoint(x: x1, y: y1)
                let end = rel ? VectorPoint(x: cur.x + x, y: cur.y + y) : VectorPoint(x: x, y: y)
                sampleQuadratic(from: cur, control: c1, to: end, steps: 8).forEach { currentPoints.append(tx($0)) }
                cur = end
                lastQuadControl = c1
                lastCubicControl = nil
            case "T", "t":
                let rel = (currentCmd == "t")
                guard let x = nextDouble(), let y = nextDouble() else { idx += 1; break }
                let c1: VectorPoint
                if let lq = lastQuadControl {
                    c1 = VectorPoint(x: 2 * cur.x - lq.x, y: 2 * cur.y - lq.y)
                } else {
                    c1 = cur
                }
                let end = rel ? VectorPoint(x: cur.x + x, y: cur.y + y) : VectorPoint(x: x, y: y)
                sampleQuadratic(from: cur, control: c1, to: end, steps: 8).forEach { currentPoints.append(tx($0)) }
                cur = end
                lastQuadControl = c1
                lastCubicControl = nil
            case "A", "a":
                let rel = (currentCmd == "a")
                guard let rx = nextDouble(), let ry = nextDouble(),
                      let xAxisRotation = nextDouble(),
                      let largeArc = nextDouble(), let sweep = nextDouble(),
                      let x = nextDouble(), let y = nextDouble() else { idx += 1; break }
                let end = rel ? VectorPoint(x: cur.x + x, y: cur.y + y) : VectorPoint(x: x, y: y)
                sampleEllipticalArc(
                    from: cur,
                    to: end,
                    rx: abs(rx),
                    ry: abs(ry),
                    xAxisRotationDegrees: xAxisRotation,
                    largeArc: largeArc != 0,
                    sweep: sweep != 0
                ).forEach { currentPoints.append(tx($0)) }
                cur = end
                lastCubicControl = nil
                lastQuadControl = nil
            default:
                idx += 1
            }
        }
        if !currentPoints.isEmpty {
            subpaths.append(VectorSubpath(points: currentPoints, isClosed: false))
        }
        return subpaths
    }

    private static func sampleQuadratic(from p0: VectorPoint, control c1: VectorPoint, to p2: VectorPoint, steps: Int) -> [VectorPoint] {
        var out: [VectorPoint] = []
        let n = max(2, steps)
        for s in 1...n {
            let t = Double(s) / Double(n)
            let mt = 1.0 - t
            let x = mt * mt * p0.x + 2 * mt * t * c1.x + t * t * p2.x
            let y = mt * mt * p0.y + 2 * mt * t * c1.y + t * t * p2.y
            out.append(VectorPoint(x: x, y: y))
        }
        return out
    }

    /// W3C SVG 1.1 F.6.5 endpoint-to-center elliptical arc parameterization.
    private static func sampleEllipticalArc(
        from p1: VectorPoint,
        to p2: VectorPoint,
        rx rawRX: Double,
        ry rawRY: Double,
        xAxisRotationDegrees: Double,
        largeArc: Bool,
        sweep: Bool
    ) -> [VectorPoint] {
        if hypot(p2.x - p1.x, p2.y - p1.y) < 1e-6 { return [] }
        if rawRX < 1e-6 || rawRY < 1e-6 { return [p2] }

        let phi = xAxisRotationDegrees * .pi / 180.0
        let cosPhi = cos(phi)
        let sinPhi = sin(phi)

        let dx2 = (p1.x - p2.x) * 0.5
        let dy2 = (p1.y - p2.y) * 0.5
        let x1p = cosPhi * dx2 + sinPhi * dy2
        let y1p = -sinPhi * dx2 + cosPhi * dy2

        var rx = rawRX
        var ry = rawRY
        let lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
        if lambda > 1.0 {
            let root = sqrt(lambda)
            rx *= root
            ry *= root
        }

        let rx2 = rx * rx
        let ry2 = ry * ry
        let x1p2 = x1p * x1p
        let y1p2 = y1p * y1p
        let num = max(0.0, rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2)
        let den = max(1e-12, rx2 * y1p2 + ry2 * x1p2)
        let coef = (largeArc == sweep ? -1.0 : 1.0) * sqrt(num / den)
        let cxp = coef * (rx * y1p / ry)
        let cyp = coef * -(ry * x1p / rx)

        let cx = cosPhi * cxp - sinPhi * cyp + (p1.x + p2.x) * 0.5
        let cy = sinPhi * cxp + cosPhi * cyp + (p1.y + p2.y) * 0.5

        func vectorAngle(_ ux: Double, _ uy: Double, _ vx: Double, _ vy: Double) -> Double {
            let dot = ux * vx + uy * vy
            let len = max(1e-12, hypot(ux, uy) * hypot(vx, vy))
            var ang = acos(max(-1.0, min(1.0, dot / len)))
            if ux * vy - uy * vx < 0 { ang = -ang }
            return ang
        }

        let ux = (x1p - cxp) / rx
        let uy = (y1p - cyp) / ry
        let vx = (-x1p - cxp) / rx
        let vy = (-y1p - cyp) / ry

        let theta1 = vectorAngle(1, 0, ux, uy)
        var dTheta = vectorAngle(ux, uy, vx, vy)
        if !sweep && dTheta > 0 {
            dTheta -= 2.0 * .pi
        } else if sweep && dTheta < 0 {
            dTheta += 2.0 * .pi
        }

        let steps = max(8, min(64, Int(ceil(abs(dTheta) / (.pi / 12.0)))))
        var out: [VectorPoint] = []
        out.reserveCapacity(steps)
        for s in 1...steps {
            let angle = theta1 + dTheta * (Double(s) / Double(steps))
            let cosA = cos(angle)
            let sinA = sin(angle)
            let x = cosPhi * rx * cosA - sinPhi * ry * sinA + cx
            let y = sinPhi * rx * cosA + cosPhi * ry * sinA + cy
            out.append(VectorPoint(x: x, y: y))
        }
        return out
    }

    private static func sampleCubic(from p0: VectorPoint, c1: VectorPoint, c2: VectorPoint, to p3: VectorPoint, steps: Int) -> [VectorPoint] {
        var out: [VectorPoint] = []
        for s in 1...max(2, steps) {
            let t = Double(s) / Double(steps)
            let mt = 1.0 - t
            let x = mt * mt * mt * p0.x
                + 3 * mt * mt * t * c1.x
                + 3 * mt * t * t * c2.x
                + t * t * t * p3.x
            let y = mt * mt * mt * p0.y
                + 3 * mt * mt * t * c1.y
                + 3 * mt * t * t * c2.y
                + t * t * t * p3.y
            out.append(VectorPoint(x: x, y: y))
        }
        return out
    }

    private static func tokenizePathD(_ d: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for ch in d {
            if ch.isLetter && ch != "e" && ch != "E" {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
                tokens.append(String(ch))
            } else if ch == "," || ch.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else if (ch == "-" || ch == "+") && !current.isEmpty && !current.hasSuffix("e") && !current.hasSuffix("E") {
                tokens.append(current)
                current = ch == "-" ? "-" : ""
            } else if ch == "." && current.contains(".") {
                tokens.append(current)
                current = "."
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }
    /// Parses compact SVG coordinate/number lists (e.g. `"0,0 20-10 .5.5 1e-2"`).
    internal static func parseNumberList(_ raw: String) -> [Double] {
        tokenizePathD(raw).compactMap { tok -> Double? in
            guard let v = Double(tok), v.isFinite else { return nil }
            return v
        }
    }
}

// MARK: - XMLParser Delegate

private final class SVGXMLParserDelegate: NSObject, XMLParserDelegate {
    struct GroupContext {
        var transform: CGAffineTransform = .identity
        var clipRect: VectorRect? = nil
        var strokeHex: String? = nil
        var fillHex: String? = nil
        var hasExplicitFill: Bool = false
        var strokeWidth: Double? = nil
        var opacity: Double = 1.0
        var isPageGroup: Bool = false
        var isSignatureGroup: Bool = false
        var signerName: String? = nil
        var isStampGroup: Bool = false
        var stampKind: VectorStampKind? = nil
    }

    let defaultTitle: String
    var sawSVGElement: Bool = false
    var svgWidth: Double = 595.28
    var svgHeight: Double = 841.89
    var pages: [VectorPage] = []
    var currentPage: VectorPage
    var groupStack: [GroupContext] = [GroupContext()]
    var svgDepth: Int = 0
    var signatureStrokesAccumulator: [[VectorPoint]] = []
    var activeTextAttributes: [String: String]? = nil
    var activeTextAccumulator: String = ""

    init(defaultTitle: String) {
        self.defaultTitle = defaultTitle
        self.currentPage = VectorPage(title: "Page 1", width: 595.28, height: 841.89)
    }

    func buildPages() -> [VectorPage] {
        if pages.isEmpty {
            var p = currentPage
            p.width = svgWidth
            p.height = svgHeight
            return [p]
        }
        return pages
    }

    private func effectiveTransform(for attrs: [String: String]) -> (transform: CGAffineTransform, clip: VectorRect?) {
        let g = groupStack.last ?? GroupContext()
        var t = g.transform
        if let rawTransform = attrs["transform"] {
            let local = parseTransformMatrix(rawTransform)
            // SVG applies local transform first, then ancestor group transforms.
            t = local.concatenating(t)
        }
        return (t, g.clipRect)
    }

    private func decomposeBox(
        localCenter: VectorPoint,
        localWidth: Double,
        localHeight: Double,
        transform t: CGAffineTransform
    ) -> (frame: VectorRect, scale: VectorPoint, rotationDegrees: Double) {
        let mappedCenter = CGPoint(x: localCenter.x, y: localCenter.y).applying(t)
        let sx = max(1e-6, hypot(Double(t.a), Double(t.b)))
        let sy = max(1e-6, hypot(Double(t.c), Double(t.d)))
        let det = Double(t.a) * Double(t.d) - Double(t.b) * Double(t.c)
        let rawRot: Double
        if det < 0, Double(t.a) < 0 {
            rawRot = atan2(-Double(t.b), -Double(t.a)) * 180.0 / .pi
        } else {
            rawRot = atan2(Double(t.b), Double(t.a)) * 180.0 / .pi
        }
        let rot = abs(rawRot) < 1e-6 ? 0.0 : rawRot
        let w = abs(localWidth) * sx
        let h = abs(localHeight) * sy
        let frame = VectorRect(
            x: Double(mappedCenter.x) - w * 0.5,
            y: Double(mappedCenter.y) - h * 0.5,
            width: w,
            height: h
        )
        return (frame, VectorPoint(x: sx, y: sy), rot)
    }

    private func transformScale(of t: CGAffineTransform) -> VectorPoint {
        VectorPoint(x: hypot(Double(t.a), Double(t.b)), y: hypot(Double(t.c), Double(t.d)))
    }

    private func applyGroupStyleAttributes(_ attrs: [String: String], to ctx: inout GroupContext) {
        if let s = attrs["stroke"] { ctx.strokeHex = normalizeColor(s) }
        if let f = attrs["fill"] {
            ctx.hasExplicitFill = true
            ctx.fillHex = normalizeColor(f)
        }
        if let sw = parseDimension(attrs["stroke-width"]) { ctx.strokeWidth = sw }
        if let opStr = attrs["opacity"], let op = Double(opStr) {
            ctx.opacity *= min(1.0, max(0.0, op))
        }
    }

    private func computeViewBoxTransform(
        viewport: VectorRect,
        viewBox: (minX: Double, minY: Double, width: Double, height: Double),
        preserveAspectRatio: String?
    ) -> (offsetX: Double, offsetY: Double, scaleX: Double, scaleY: Double) {
        let vbW = max(1e-6, viewBox.width)
        let vbH = max(1e-6, viewBox.height)
        let par = (preserveAspectRatio ?? "xMidYMid meet").lowercased()
        let rawSX = viewport.width / vbW
        let rawSY = viewport.height / vbH

        if par.contains("none") {
            return (
                offsetX: viewport.x - viewBox.minX * rawSX,
                offsetY: viewport.y - viewBox.minY * rawSY,
                scaleX: rawSX,
                scaleY: rawSY
            )
        }

        let isSlice = par.contains("slice")
        let s = isSlice ? max(rawSX, rawSY) : min(rawSX, rawSY)
        let mappedW = vbW * s
        let mappedH = vbH * s

        let alignX: Double
        if par.contains("xmin") {
            alignX = 0
        } else if par.contains("xmax") {
            alignX = viewport.width - mappedW
        } else {
            alignX = (viewport.width - mappedW) * 0.5
        }

        let alignY: Double
        if par.contains("ymin") {
            alignY = 0
        } else if par.contains("ymax") {
            alignY = viewport.height - mappedH
        } else {
            alignY = (viewport.height - mappedH) * 0.5
        }

        return (
            offsetX: viewport.x + alignX - viewBox.minX * s,
            offsetY: viewport.y + alignY - viewBox.minY * s,
            scaleX: s,
            scaleY: s
        )
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = elementName.lowercased()
        let attrs = mergedAttributes(attributeDict)

        switch name {
        case "svg":
            sawSVGElement = true
            var parsedViewBox: (minX: Double, minY: Double, width: Double, height: Double)? = nil
            if let vb = attrs["viewBox"] ?? attrs["viewbox"] {
                let nums = SVGCodec.parseNumberList(vb)
                if nums.count == 4, nums[2] > 0, nums[3] > 0 {
                    parsedViewBox = (nums[0], nums[1], nums[2], nums[3])
                }
            }

            if svgDepth == 0 {
                let explicitW = parseDimension(attrs["width"])
                let explicitH = parseDimension(attrs["height"])
                if let vb = parsedViewBox {
                    svgWidth = max(64, explicitW ?? vb.width)
                    svgHeight = max(64, explicitH ?? vb.height)
                } else {
                    if let w = explicitW { svgWidth = max(64, w) }
                    if let h = explicitH { svgHeight = max(64, h) }
                }
                currentPage.width = svgWidth
                currentPage.height = svgHeight

                var ctx = groupStack.last ?? GroupContext()
                if let vb = parsedViewBox {
                    let vp = VectorRect(x: 0, y: 0, width: svgWidth, height: svgHeight)
                    let (ox, oy, sx, sy) = computeViewBoxTransform(
                        viewport: vp,
                        viewBox: vb,
                        preserveAspectRatio: attrs["preserveAspectRatio"] ?? attrs["preserveaspectratio"]
                    )
                    ctx.transform = CGAffineTransform(a: CGFloat(sx), b: 0, c: 0, d: CGFloat(sy), tx: CGFloat(ox), ty: CGFloat(oy))
                }
                applyGroupStyleAttributes(attrs, to: &ctx)
                groupStack.append(ctx)
            } else {
                var ctx = groupStack.last ?? GroupContext()
                ctx.isPageGroup = false
                let parentT = ctx.transform
                let parentSc = transformScale(of: parentT)

                let rawX = parseDimension(attrs["x"]) ?? 0
                let rawY = parseDimension(attrs["y"]) ?? 0
                let rawW = parseDimension(attrs["width"]) ?? (svgWidth / max(1e-6, parentSc.x))
                let rawH = parseDimension(attrs["height"]) ?? (svgHeight / max(1e-6, parentSc.y))
                let origin = CGPoint(x: rawX, y: rawY).applying(parentT)
                let pageViewport = VectorRect(
                    x: Double(origin.x),
                    y: Double(origin.y),
                    width: max(1.0, rawW * parentSc.x),
                    height: max(1.0, rawH * parentSc.y)
                )
                if attrs["overflow"]?.lowercased() != "visible" {
                    if let existingClip = ctx.clipRect {
                        ctx.clipRect = existingClip.intersecting(pageViewport) ?? pageViewport
                    } else {
                        ctx.clipRect = pageViewport
                    }
                }
                if let vb = parsedViewBox {
                    let (ox, oy, sx, sy) = computeViewBoxTransform(
                        viewport: pageViewport,
                        viewBox: vb,
                        preserveAspectRatio: attrs["preserveAspectRatio"] ?? attrs["preserveaspectratio"]
                    )
                    ctx.transform = CGAffineTransform(a: CGFloat(sx), b: 0, c: 0, d: CGFloat(sy), tx: CGFloat(ox), ty: CGFloat(oy))
                } else {
                    ctx.transform = CGAffineTransform(translationX: CGFloat(rawX), y: CGFloat(rawY)).concatenating(parentT)
                }
                applyGroupStyleAttributes(attrs, to: &ctx)
                groupStack.append(ctx)
            }
            svgDepth += 1

        case "g":
            var ctx = groupStack.last ?? GroupContext()
            ctx.isPageGroup = false
            if let pageTitle = attrs["data-page-title"] {
                ctx.isPageGroup = true
                ctx.transform = .identity
                ctx.clipRect = nil
                let pw = parseDimension(attrs["data-page-width"]) ?? svgWidth
                let ph = parseDimension(attrs["data-page-height"]) ?? svgHeight
                currentPage = VectorPage(title: pageTitle, width: pw, height: ph)
            } else {
                if let transform = attrs["transform"] {
                    let local = parseTransformMatrix(transform)
                    ctx.transform = local.concatenating(ctx.transform)
                }
                if attrs["data-role"] == "signature" {
                    ctx.isSignatureGroup = true
                    ctx.signerName = attrs["data-signer"] ?? ""
                    signatureStrokesAccumulator.removeAll()
                } else if attrs["data-role"] == "stamp" {
                    ctx.isStampGroup = true
                    ctx.stampKind = attrs["data-kind"].flatMap(VectorStampKind.init(rawValue:)) ?? .approved
                }
            }
            applyGroupStyleAttributes(attrs, to: &ctx)
            groupStack.append(ctx)

        case "rect":
            if attrs["data-role"] == "page-background" {
                if let fill = normalizeColor(attrs["fill"]) {
                    currentPage.backgroundColorHex = fill
                }
                return
            }
            if groupStack.last?.isStampGroup == true { return }
            let rawW = parseDimension(attrs["width"]) ?? 60
            let rawH = parseDimension(attrs["height"]) ?? 40
            guard rawW > 1e-6, rawH > 1e-6 else { return }
            let rawX = parseDimension(attrs["x"]) ?? 0
            let rawY = parseDimension(attrs["y"]) ?? 0
            let (t, clip) = effectiveTransform(for: attrs)
            let (baseFrame, sc, rot) = decomposeBox(
                localCenter: VectorPoint(x: rawX + rawW * 0.5, y: rawY + rawH * 0.5),
                localWidth: rawW,
                localHeight: rawH,
                transform: t
            )
            let rawRX = parseDimension(attrs["rx"]) ?? parseDimension(attrs["ry"]) ?? 0
            let rx = min(max(0, rawRX) * sc.x, min(baseFrame.width, baseFrame.height) * 0.5)
            if clip == nil, abs(rot) < 0.01,
               baseFrame.x <= 0.5 && baseFrame.y <= 0.5 && abs(baseFrame.width - currentPage.width) < 2 && abs(baseFrame.height - currentPage.height) < 2,
               currentPage.elements.isEmpty, let fill = normalizeColor(attrs["fill"]) {
                currentPage.backgroundColorHex = fill
                return
            }
            let style = buildStyle(from: attrs, scale: sc, defaultFill: "#111317")
            let shapeType: VectorShapeType = rx > 0.5 ? .roundedRectangle : .rectangle
            var rectFrame = baseFrame
            var rectClip = clip
            if let clip, rx <= 0.5, style.strokeColorHex == nil, abs(rot) < 0.01,
               let clippedFrame = rectFrame.intersecting(clip) {
                rectFrame = clippedFrame
                rectClip = nil
            }
            let el = VectorElement(
                name: rx > 0.5 ? L("Cadre arrondi", "Rounded Box") : L("Rectangle", "Rectangle"),
                kind: .shape(ShapePayload(shapeType: shapeType, cornerRadius: rx)),
                frame: rectFrame,
                clipRect: rectClip,
                rotationDegrees: rot,
                style: style
            )
            currentPage.elements.append(el)

        case "circle", "ellipse":
            let rawCX = parseDimension(attrs["cx"]) ?? 0
            let rawCY = parseDimension(attrs["cy"]) ?? 0
            let rawRX: Double
            let rawRY: Double
            if name == "circle" {
                let r = parseDimension(attrs["r"]) ?? 25
                rawRX = r
                rawRY = r
            } else {
                rawRX = parseDimension(attrs["rx"]) ?? 30
                rawRY = parseDimension(attrs["ry"]) ?? 20
            }
            guard rawRX > 1e-6, rawRY > 1e-6 else { return }
            let (t, clip) = effectiveTransform(for: attrs)
            let (frame, sc, rot) = decomposeBox(
                localCenter: VectorPoint(x: rawCX, y: rawCY),
                localWidth: rawRX * 2,
                localHeight: rawRY * 2,
                transform: t
            )
            let style = buildStyle(from: attrs, scale: sc, defaultFill: nil)
            let el = VectorElement(
                name: L("Ellipse", "Ellipse"),
                kind: .shape(ShapePayload(shapeType: .ellipse)),
                frame: frame,
                clipRect: clip,
                rotationDegrees: rot,
                style: style
            )
            currentPage.elements.append(el)

        case "line":
            let (t, clip) = effectiveTransform(for: attrs)
            let p1 = CGPoint(x: parseDimension(attrs["x1"]) ?? 0, y: parseDimension(attrs["y1"]) ?? 0).applying(t)
            let p2 = CGPoint(x: parseDimension(attrs["x2"]) ?? 80, y: parseDimension(attrs["y2"]) ?? 80).applying(t)
            let pts = [VectorPoint(x: Double(p1.x), y: Double(p1.y)), VectorPoint(x: Double(p2.x), y: Double(p2.y))]
            let bounds = VectorRect.bounding(pts, minSize: 4.0)
            let norm = pts.map { pt in
                VectorPoint(
                    x: (pt.x - bounds.x) / max(1.0, bounds.width),
                    y: (pt.y - bounds.y) / max(1.0, bounds.height)
                )
            }
            var style = buildStyle(from: attrs, scale: transformScale(of: t), defaultFill: nil)
            if style.strokeColorHex == nil { style.strokeColorHex = "#111317" }
            let el = VectorElement(
                name: L("Ligne", "Line"),
                kind: .path(PathPayload(subpaths: [VectorSubpath(points: norm, isClosed: false)])),
                frame: bounds,
                clipRect: clip,
                rotationDegrees: 0,
                style: style
            )
            currentPage.elements.append(el)

        case "polyline", "polygon":
            guard let rawPts = attrs["points"] else { return }
            let (t, clip) = effectiveTransform(for: attrs)
            let coords = SVGCodec.parseNumberList(rawPts)
            var pts: [VectorPoint] = []
            var i = 0
            while i + 1 < coords.count {
                let mapped = CGPoint(x: coords[i], y: coords[i + 1]).applying(t)
                pts.append(VectorPoint(x: Double(mapped.x), y: Double(mapped.y)))
                i += 2
            }
            guard pts.count >= 2 else { return }
            let bounds = VectorRect.bounding(pts, minSize: 4.0)
            let norm = pts.map { pt in
                VectorPoint(
                    x: (pt.x - bounds.x) / max(1.0, bounds.width),
                    y: (pt.y - bounds.y) / max(1.0, bounds.height)
                )
            }
            let style = buildStyle(from: attrs, scale: transformScale(of: t), defaultFill: name == "polygon" ? "#111317" : nil)
            let el = VectorElement(
                name: name == "polygon" ? L("Polygone", "Polygon") : L("Polyligne", "Polyline"),
                kind: .path(PathPayload(subpaths: [VectorSubpath(points: norm, isClosed: name == "polygon")])),
                frame: bounds,
                clipRect: clip,
                rotationDegrees: 0,
                style: style
            )
            currentPage.elements.append(el)

        case "path":
            guard let d = attrs["d"], !d.isEmpty else { return }
            let (t, clip) = effectiveTransform(for: attrs)
            let rawSubpaths = SVGCodec.parsePathData(d, transform: t)
            let allPoints = rawSubpaths.flatMap(\.points)
            guard !allPoints.isEmpty else { return }
            if groupStack.last?.isSignatureGroup == true {
                for sub in rawSubpaths {
                    signatureStrokesAccumulator.append(sub.points)
                }
                return
            }
            let bounds = VectorRect.bounding(allPoints, minSize: 4.0)
            let normSubpaths = rawSubpaths.map { sub in
                VectorSubpath(
                    points: sub.points.map { pt in
                        VectorPoint(
                            x: (pt.x - bounds.x) / max(1.0, bounds.width),
                            y: (pt.y - bounds.y) / max(1.0, bounds.height)
                        )
                    },
                    isClosed: sub.isClosed
                )
            }
            var style = buildStyle(from: attrs, scale: transformScale(of: t), defaultFill: nil)
            if style.strokeColorHex == nil && style.fillColorHex == nil {
                style.strokeColorHex = "#111317"
            }
            let el = VectorElement(
                name: attrs["id"] ?? L("Tracé vectoriel", "Vector Path"),
                kind: .path(PathPayload(subpaths: normSubpaths)),
                frame: bounds,
                clipRect: clip,
                rotationDegrees: 0,
                style: style
            )
            currentPage.elements.append(el)

        case "text":
            if groupStack.last?.isSignatureGroup == true || groupStack.last?.isStampGroup == true {
                return
            }
            activeTextAttributes = attrs
            activeTextAccumulator = ""

        case "tspan":
            if activeTextAttributes != nil && !activeTextAccumulator.isEmpty {
                activeTextAccumulator += "\n"
            }

        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if activeTextAttributes != nil {
            activeTextAccumulator += string
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = elementName.lowercased()
        if name == "text", let attrs = activeTextAttributes {
            var trimmed = activeTextAccumulator.trimmingCharacters(in: .whitespacesAndNewlines)
            activeTextAttributes = nil
            activeTextAccumulator = ""
            guard !trimmed.isEmpty else { return }
            if attrs["text-transform"]?.lowercased() == "uppercase" {
                trimmed = trimmed.uppercased()
            }
            let (t, clip) = effectiveTransform(for: attrs)
            let sc = transformScale(of: t)
            let rot = atan2(Double(t.b), Double(t.a)) * 180.0 / .pi
            let cleanRot = abs(rot) < 1e-6 ? 0.0 : rot
            let fontSize = max(1.0, (parseDimension(attrs["font-size"]) ?? 14.0) * sc.y)
            let anchorPt = CGPoint(x: parseDimension(attrs["x"]) ?? 0.0, y: parseDimension(attrs["y"]) ?? 0.0).applying(t)
            let rawX = Double(anchorPt.x)
            let rawY = Double(anchorPt.y)
            let fwLower = attrs["font-weight"]?.lowercased() ?? ""
            let fwNum = Int(fwLower) ?? 400
            let isBold = fwLower.contains("bold") || fwLower.contains("black") || fwLower.contains("heavy") || fwNum >= 600
            let isItalic = (attrs["font-style"]?.lowercased().contains("italic") == true)
            let fontFamily = resolveSVGFontFamily(attrs["font-family"])
            let letterSpacing = (parseDimension(attrs["letter-spacing"]) ?? 0.0) * sc.x
            let g = groupStack.last ?? GroupContext()
            let fillHex = normalizeColor(attrs["fill"]) ?? g.fillHex ?? "#111317"
            let opacity = (Double(attrs["opacity"] ?? "") ?? 1.0) * g.opacity

            let alignment: TextAlignmentMode
            switch attrs["text-anchor"]?.lowercased() {
            case "middle":
                alignment = .center
            case "end":
                alignment = .right
            default:
                alignment = .left
            }

            var payload = TextPayload(
                text: trimmed,
                fontFamily: fontFamily,
                fontSize: fontSize,
                isBold: isBold,
                isItalic: isItalic,
                alignment: alignment,
                letterSpacing: letterSpacing
            )
            let ctFont = PDFCodec.resolveCTFont(for: payload, size: CGFloat(fontSize))
            let baselineOff = Double(CTFontGetCapHeight(ctFont))
            payload.baselineOffset = baselineOff

            let lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false)
            let measuredW = PDFCodec.measureTextWidth(for: payload)
            let estWidth = max(4.0, measuredW + 2.0)
            let estHeight = max(fontSize * 1.15, Double(lines.count) * fontSize * 1.25)

            let boxX: Double
            switch alignment {
            case .center:
                boxX = rawX - estWidth * 0.5
            case .right:
                boxX = rawX - estWidth
            case .left:
                boxX = rawX
            }

            let el = VectorElement(
                name: String(trimmed.prefix(28)),
                kind: .text(payload),
                frame: VectorRect(x: boxX, y: rawY - baselineOff, width: estWidth, height: estHeight),
                clipRect: clip,
                rotationDegrees: cleanRot,
                style: VectorStyle(strokeColorHex: nil, fillColorHex: fillHex, strokeWidth: 0, opacity: opacity)
            )
            currentPage.elements.append(el)
        } else if name == "svg" {
            svgDepth = max(0, svgDepth - 1)
            if groupStack.count > 1 {
                _ = groupStack.popLast()
            }
        } else if name == "g" {
            guard let popped = groupStack.popLast() else { return }
            if popped.isPageGroup {
                pages.append(currentPage)
            } else if popped.isSignatureGroup, !signatureStrokesAccumulator.isEmpty {
                let signer = popped.signerName ?? ""
                let sigEl = VectorOperations.makeFreehandSignatureElement(
                    pageStrokes: signatureStrokesAccumulator,
                    signerName: signer,
                    colorHex: popped.strokeHex ?? "#1E3A8A"
                )
                currentPage.elements.append(sigEl)
                signatureStrokesAccumulator.removeAll()
            } else if popped.isStampGroup, let kind = popped.stampKind {
                let stampEl = VectorOperations.makeStampElement(
                    kind: kind,
                    at: VectorPoint(x: currentPage.width * 0.72, y: currentPage.height * 0.82)
                )
                currentPage.elements.append(stampEl)
            }
        }
    }

    // MARK: - Attribute Helpers

    private func mergedAttributes(_ dict: [String: String]) -> [String: String] {
        var out = dict
        if let styleStr = dict["style"] {
            for pair in styleStr.split(separator: ";") {
                let kv = pair.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if kv.count == 2 {
                    out[kv[0].lowercased()] = kv[1]
                }
            }
        }
        return out
    }

    private func buildStyle(from attrs: [String: String], scale: VectorPoint, defaultFill: String?) -> VectorStyle {
        let g = groupStack.last ?? GroupContext()
        let rawFill = attrs["fill"]
        let fillHex: String?
        if let rf = rawFill {
            fillHex = normalizeColor(rf)
        } else if g.hasExplicitFill {
            fillHex = g.fillHex
        } else {
            fillHex = defaultFill
        }
        let rawStroke = attrs["stroke"]
        let strokeHex: String?
        if let rs = rawStroke {
            strokeHex = normalizeColor(rs)
        } else {
            strokeHex = g.strokeHex
        }
        let rawSW = parseDimension(attrs["stroke-width"]) ?? g.strokeWidth ?? (strokeHex != nil ? 1.6 : 0.0)
        let avgScale = (abs(scale.x) + abs(scale.y)) * 0.5
        let sw = rawSW * avgScale
        let elemOp = Double(attrs["opacity"] ?? "") ?? 1.0
        let fillOp = Double(attrs["fill-opacity"] ?? "") ?? 1.0
        let strokeOp = Double(attrs["stroke-opacity"] ?? "") ?? 1.0
        let op = elemOp * min(fillOp, strokeOp) * g.opacity
        let dashed = attrs["stroke-dasharray"] != nil && attrs["stroke-dasharray"] != "none"
        return VectorStyle(strokeColorHex: strokeHex, fillColorHex: fillHex, strokeWidth: sw, opacity: op, dashed: dashed)
    }

    private func resolveSVGFontFamily(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "Helvetica Neue" }
        let candidates = raw.split(separator: ",").map {
            $0.replacingOccurrences(of: "'", with: "")
              .replacingOccurrences(of: "\"", with: "")
              .trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        for cand in candidates {
            let lower = cand.lowercased()
            if lower == "sans-serif" || lower == "system-ui" {
                return "Helvetica Neue"
            }
            if lower == "serif" {
                return "Georgia"
            }
            if lower == "monospace" {
                return "Menlo"
            }
            let ct = CTFontCreateWithName(cand as CFString, 12.0, nil)
            let actualFam = (CTFontCopyFamilyName(ct) as String).lowercased()
            if actualFam == lower {
                return cand
            }
        }
        return "Helvetica Neue"
    }

    private func normalizeColor(_ raw: String?) -> String? {
        guard let c = RGBAColor(hex: raw) else { return nil }
        return c.hexString
    }

    private func parseDimension(_ raw: String?) -> Double? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if raw.hasSuffix("%") { return nil }
        let cleaned = raw
            .replacingOccurrences(of: "px", with: "")
            .replacingOccurrences(of: "pt", with: "")
        if cleaned.hasSuffix("mm"), let v = Double(cleaned.dropLast(2)) {
            return v * 72.0 / 25.4
        }
        if cleaned.hasSuffix("cm"), let v = Double(cleaned.dropLast(2)) {
            return v * 72.0 / 2.54
        }
        if cleaned.hasSuffix("in"), let v = Double(cleaned.dropLast(2)) {
            return v * 72.0
        }
        if cleaned.hasSuffix("pc"), let v = Double(cleaned.dropLast(2)) {
            return v * 12.0
        }
        return Double(cleaned)
    }

    /// Parses a full SVG transform list left-to-right into a single `CGAffineTransform`.
    /// Supports `matrix`, `translate`, `scale`, `rotate(deg[,cx,cy])`, `skewX`, and `skewY`.
    private func parseTransformMatrix(_ raw: String) -> CGAffineTransform {
        var result = CGAffineTransform.identity
        var idx = raw.startIndex
        while idx < raw.endIndex {
            // Skip whitespace and commas between transform operations
            while idx < raw.endIndex && (raw[idx].isWhitespace || raw[idx] == ",") {
                idx = raw.index(after: idx)
            }
            guard idx < raw.endIndex else { break }
            let nameStart = idx
            while idx < raw.endIndex && raw[idx].isLetter {
                idx = raw.index(after: idx)
            }
            let fnName = raw[nameStart..<idx].lowercased()
            while idx < raw.endIndex && raw[idx].isWhitespace {
                idx = raw.index(after: idx)
            }
            guard idx < raw.endIndex, raw[idx] == "(" else {
                if idx < raw.endIndex { idx = raw.index(after: idx) }
                continue
            }
            let argStart = raw.index(after: idx)
            guard let closeIdx = raw[argStart...].firstIndex(of: ")") else { break }
            let nums = SVGCodec.parseNumberList(String(raw[argStart..<closeIdx]))
            idx = raw.index(after: closeIdx)

            var op = CGAffineTransform.identity
            switch fnName {
            case "matrix":
                if nums.count >= 6 {
                    op = CGAffineTransform(
                        a: CGFloat(nums[0]), b: CGFloat(nums[1]),
                        c: CGFloat(nums[2]), d: CGFloat(nums[3]),
                        tx: CGFloat(nums[4]), ty: CGFloat(nums[5])
                    )
                }
            case "translate":
                if let tx = nums.first {
                    let ty = nums.count > 1 ? nums[1] : 0.0
                    op = CGAffineTransform(translationX: CGFloat(tx), y: CGFloat(ty))
                }
            case "scale":
                if let sx = nums.first {
                    let sy = nums.count > 1 ? nums[1] : sx
                    op = CGAffineTransform(scaleX: CGFloat(sx), y: CGFloat(sy))
                }
            case "rotate":
                if let deg = nums.first {
                    let rad = CGFloat(deg * .pi / 180.0)
                    if nums.count >= 3 {
                        let cx = CGFloat(nums[1])
                        let cy = CGFloat(nums[2])
                        op = CGAffineTransform(translationX: -cx, y: -cy)
                            .concatenating(CGAffineTransform(rotationAngle: rad))
                            .concatenating(CGAffineTransform(translationX: cx, y: cy))
                    } else {
                        op = CGAffineTransform(rotationAngle: rad)
                    }
                }
            case "skewx":
                if let deg = nums.first {
                    op = CGAffineTransform(a: 1, b: 0, c: CGFloat(tan(deg * .pi / 180.0)), d: 1, tx: 0, ty: 0)
                }
            case "skewy":
                if let deg = nums.first {
                    op = CGAffineTransform(a: 1, b: CGFloat(tan(deg * .pi / 180.0)), c: 0, d: 1, tx: 0, ty: 0)
                }
            default:
                continue
            }
            // In SVG, `transform="A B"` applies B first, then A: p' = (p * B) * A = p * (B.concatenating(A)).
            result = op.concatenating(result)
        }
        return result
    }
}
