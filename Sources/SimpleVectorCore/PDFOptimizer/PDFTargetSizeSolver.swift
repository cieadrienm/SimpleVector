import Foundation
import ImageIO

// MARK: - Main PDF Optimizer Entry Point & Target Size Solver

public enum PDFOptimizer {

    /// Fast read-only audit of a PDF's size breakdown and image inventory (no re-encoding).
    public static func analyze(data: Data) throws -> PDFOptimizationReport {
        let t0 = Date()
        let graph = try PDFObjectGraph.parse(data: data)
        let breakdown = PDFStructuralOptimizer.computeBreakdown(graph: graph, totalFileBytes: data.count)
        let (pageCount, placements) = PDFImageAnalyzer.analyzePlacements(in: graph)
        let analyzedImages = PDFImageAnalyzer.analyzeAllImages(in: graph, placements: placements)

        let imageReports = analyzedImages.map { img in
            PDFImageReport(
                id: img.objectNumber,
                pageIndices: img.placement.pageIndices.sorted(),
                imageClass: img.imageClass,
                originalWidth: img.width,
                originalHeight: img.height,
                optimizedWidth: img.width,
                optimizedHeight: img.height,
                effectiveDPI: img.effectiveDPI,
                targetDPI: img.effectiveDPI,
                visualAreaPt2: img.placement.maxVisualAreaPt2,
                originalBytes: img.originalBytes,
                optimizedBytes: img.originalBytes,
                originalCodec: img.originalCodec,
                optimizedCodec: img.originalCodec,
                colorSpaceBefore: img.colorSpaceName,
                colorSpaceAfter: img.colorSpaceName,
                ssim: 1.0,
                strategyNote: L("Analyse initiale", "Initial audit")
            )
        }

        return PDFOptimizationReport(
            pageCount: pageCount,
            originalBytes: data.count,
            optimizedBytes: data.count,
            breakdownBefore: breakdown,
            breakdownAfter: breakdown,
            imageReports: imageReports,
            deduplicatedObjectsCount: 0,
            strippedPrivateDataCount: 0,
            orphanObjectsRemovedCount: 0,
            averageSSIM: 1.0,
            minSSIM: 1.0,
            targetSizeBytes: nil,
            targetSizeAchieved: true,
            warningMessage: nil,
            elapsedSeconds: Date().timeIntervalSince(t0)
        )
    }

    /// Optimizes a PDF according to `options` (including optional perceptual target-size solving).
    public static func optimize(
        data: Data,
        options: PDFOptimizationOptions = .forPreset(.balanced),
        generatePreviews: Bool = false
    ) throws -> PDFOptimizationResult {
        let t0 = Date()
        let graph = try PDFObjectGraph.parse(data: data)
        let breakdownBefore = PDFStructuralOptimizer.computeBreakdown(graph: graph, totalFileBytes: data.count)

        // Phase 1: Lossless structural pass (strip PieceInfo/Thumb, GC, Flate-9, SHA-256 deduplication)
        var structuralStats = PDFStructuralOptimizer.runLosslessPass(graph: graph, options: options)

        // Phase 2: Analyze placements (CTM -> effective DPI) and classify all images
        let (pageCount, placements) = PDFImageAnalyzer.analyzePlacements(in: graph)
        guard pageCount > 0 else { throw PDFOptimizerError.emptyDocument }
        let analyzedImages = PDFImageAnalyzer.analyzeAllImages(in: graph, placements: placements)

        // Phase 3: Choose optimal candidate per image (either direct preset or Lagrangian target-size solver)
        let chosenByObj: [Int: PDFImageCandidate]
        var targetAchieved = true
        var warningMsg: String? = nil

        if let targetBytes = options.targetSizeBytes, targetBytes > 0 {
            let solved = solveTargetSize(
                graph: graph,
                images: analyzedImages,
                options: options,
                targetBytes: targetBytes
            )
            chosenByObj = solved.chosen
            targetAchieved = solved.achieved
            warningMsg = solved.warning
        } else {
            chosenByObj = optimizeImagesDirectly(
                graph: graph,
                images: analyzedImages,
                options: options
            )
        }

        // Phase 4: Apply image candidates & drop fully-opaque soft masks
        var droppedSoftMasks: Set<Int> = []
        for img in analyzedImages {
            guard let cand = chosenByObj[img.objectNumber] else { continue }
            if cand.dropSoftMask {
                droppedSoftMasks.insert(img.objectNumber)
            } else {
                PDFImageOptimizer.applyCandidate(cand, toObject: img.objectNumber, in: graph)
            }
        }

        if !droppedSoftMasks.isEmpty {
            for (objNum, val) in graph.objects {
                if case .stream(var dict, let raw) = val,
                   let smRef = dict["SMask"]?.refObjectNumber,
                   droppedSoftMasks.contains(smRef) {
                    dict.removeValue(forKey: "SMask")
                    graph.objects[objNum] = .stream(dict: dict, data: raw)
                }
            }
        }

        // Post-image deduplication & GC (re-encoded images or dropped masks may now be identical/unreachable)
        if options.deduplicateStreams {
            structuralStats.deduplicatedObjectsCount += PDFStructuralOptimizer.deduplicateIdenticalStreams(in: graph)
        }
        structuralStats.orphanObjectsRemovedCount += PDFStructuralOptimizer.collectGarbage(in: graph)

        // Phase 5: Serialize final PDF
        let outData = try graph.serialize(useObjectStreams: options.useObjectStreams)

        // Re-check target achievement against actual serialized byte count
        if let targetBytes = options.targetSizeBytes, targetBytes > 0 {
            if outData.count <= targetBytes {
                targetAchieved = true
                warningMsg = nil
            } else {
                targetAchieved = false
                if warningMsg == nil {
                    warningMsg = L(
                        "Taille cible (\(PDFOptimizationReport.formatByteCount(targetBytes))) non atteignable sans dégradation excessive ; plancher atteint à \(PDFOptimizationReport.formatByteCount(outData.count)).",
                        "Target size (\(PDFOptimizationReport.formatByteCount(targetBytes))) cannot be reached without excessive loss; floor reached at \(PDFOptimizationReport.formatByteCount(outData.count))."
                    )
                }
            }
        }

        // Guard: if lossless/balanced somehow grew the file slightly (tiny already-optimal PDF), keep original
        let finalData: Data
        if options.targetSizeBytes == nil && outData.count > data.count && options.preset == .lossless {
            finalData = data
        } else {
            finalData = outData
        }

        let breakdownAfter = PDFStructuralOptimizer.computeBreakdown(graph: graph, totalFileBytes: finalData.count)

        // Build per-image reports & optional Before/After PNG previews
        var reports: [PDFImageReport] = []
        reports.reserveCapacity(analyzedImages.count)
        var ssimSum = 0.0
        var ssimCount = 0
        var minSSIM = 1.0
        var previews: [Int: (originalPNG: Data, optimizedPNG: Data)] = [:]

        for img in analyzedImages {
            let cand = chosenByObj[img.objectNumber]
            let optBytes = cand?.dropSoftMask == true ? 0 : (cand?.byteCount ?? img.originalBytes)
            let ssim = cand?.ssim ?? 1.0
            if !img.isSoftMask {
                ssimSum += ssim
                ssimCount += 1
                if ssim < minSSIM { minSSIM = ssim }
            }
            reports.append(PDFImageReport(
                id: img.objectNumber,
                pageIndices: img.placement.pageIndices.sorted(),
                imageClass: img.imageClass,
                originalWidth: img.width,
                originalHeight: img.height,
                optimizedWidth: cand?.width ?? img.width,
                optimizedHeight: cand?.height ?? img.height,
                effectiveDPI: img.effectiveDPI,
                targetDPI: cand?.targetDPI ?? img.effectiveDPI,
                visualAreaPt2: img.placement.maxVisualAreaPt2,
                originalBytes: img.originalBytes,
                optimizedBytes: optBytes,
                originalCodec: img.originalCodec,
                optimizedCodec: cand?.codecLabel ?? img.originalCodec,
                colorSpaceBefore: img.colorSpaceName,
                colorSpaceAfter: cand?.colorSpaceLabel ?? img.colorSpaceName,
                ssim: ssim,
                strategyNote: cand?.strategyNote ?? L("Conservé tel quel", "Preserved as-is")
            ))

            if generatePreviews, !img.isSoftMask, img.isDecodable,
               let origPNG = PDFImageAnalyzer.makePreviewPNG(rgba: img.rgbaPixels, width: img.width, height: img.height, maxSide: 420) {
                let optPNG: Data
                if let cand, !cand.isOriginal, let decodedOpt = decodeCandidateForPreview(cand) {
                    optPNG = PDFImageAnalyzer.makePreviewPNG(rgba: decodedOpt, width: cand.width, height: cand.height, maxSide: 420) ?? origPNG
                } else {
                    optPNG = origPNG
                }
                previews[img.objectNumber] = (origPNG, optPNG)
            }
        }

        // Sort reports by descending bytes saved so the biggest wins appear first
        reports.sort { a, b in
            if a.savedBytes != b.savedBytes { return a.savedBytes > b.savedBytes }
            return a.originalBytes > b.originalBytes
        }

        let report = PDFOptimizationReport(
            pageCount: pageCount,
            originalBytes: data.count,
            optimizedBytes: finalData.count,
            breakdownBefore: breakdownBefore,
            breakdownAfter: breakdownAfter,
            imageReports: reports,
            deduplicatedObjectsCount: structuralStats.deduplicatedObjectsCount,
            strippedPrivateDataCount: structuralStats.strippedPrivateDataCount,
            orphanObjectsRemovedCount: structuralStats.orphanObjectsRemovedCount,
            averageSSIM: ssimCount > 0 ? ssimSum / Double(ssimCount) : 1.0,
            minSSIM: minSSIM,
            targetSizeBytes: options.targetSizeBytes,
            targetSizeAchieved: targetAchieved,
            warningMessage: warningMsg,
            elapsedSeconds: Date().timeIntervalSince(t0)
        )

        return PDFOptimizationResult(data: finalData, report: report, previewPairs: previews)
    }

    // MARK: - Parallel Direct Image Optimization

    private static func optimizeImagesDirectly(
        graph: PDFObjectGraph,
        images: [PDFAnalyzedImage],
        options: PDFOptimizationOptions
    ) -> [Int: PDFImageCandidate] {
        guard !images.isEmpty else { return [:] }
        let slots = UnsafeMutablePointer<(Int, PDFImageCandidate)?>.allocate(capacity: images.count)
        slots.initialize(repeating: nil, count: images.count)
        defer {
            slots.deinitialize(count: images.count)
            slots.deallocate()
        }

        DispatchQueue.concurrentPerform(iterations: images.count) { idx in
            let img = images[idx]
            guard case .stream(let dict, let raw) = graph.objects[img.objectNumber] else { return }
            let cand = PDFImageOptimizer.optimizeImage(img, originalDict: dict, originalData: raw, options: options)
            slots[idx] = (img.objectNumber, cand)
        }

        var map: [Int: PDFImageCandidate] = [:]
        map.reserveCapacity(images.count)
        for idx in 0..<images.count {
            if let pair = slots[idx] {
                map[pair.0] = pair.1
            }
        }
        return map
    }

    // MARK: - Lagrangian Rate-Distortion Target Size Solver

    private static func solveTargetSize(
        graph: PDFObjectGraph,
        images: [PDFAnalyzedImage],
        options: PDFOptimizationOptions,
        targetBytes: Int
    ) -> (chosen: [Int: PDFImageCandidate], achieved: Bool, warning: String?) {
        // Measure baseline serialized size (after lossless structural pass, before image lossy pass)
        let baselineTotalBytes = (try? graph.serialize(useObjectStreams: options.useObjectStreams).count) ?? graph.originalByteCount
        let originalImagesSum = images.reduce(0) { $0 + $1.originalBytes }
        let fixedOverheadBytes = max(0, baselineTotalBytes - originalImagesSum)

        // Generate Pareto candidate frontiers for all images in parallel
        let frontiersPtr = UnsafeMutablePointer<[PDFImageCandidate]>.allocate(capacity: max(1, images.count))
        frontiersPtr.initialize(repeating: [], count: max(1, images.count))
        defer {
            frontiersPtr.deinitialize(count: max(1, images.count))
            frontiersPtr.deallocate()
        }

        DispatchQueue.concurrentPerform(iterations: images.count) { idx in
            let img = images[idx]
            guard case .stream(let dict, let raw) = graph.objects[img.objectNumber] else { return }
            frontiersPtr[idx] = PDFImageOptimizer.generateParetoCandidates(
                for: img,
                originalDict: dict,
                originalData: raw,
                options: options
            )
        }

        var frontiers: [[PDFImageCandidate]] = []
        frontiers.reserveCapacity(images.count)
        for i in 0..<images.count {
            frontiers.append(frontiersPtr[i])
        }

        // Start each image at its highest-quality Pareto point (index 0)
        // Prefer lossless candidate over original if SSIM == 1.0 and smaller
        var selectedIdx = [Int](repeating: 0, count: images.count)
        for i in 0..<images.count {
            let f = frontiers[i]
            while selectedIdx[i] + 1 < f.count && f[selectedIdx[i] + 1].ssim >= 0.9995 {
                selectedIdx[i] += 1
            }
        }

        // Visual area weights: larger images on the page get higher quality protection
        let weights: [Double] = images.map { img in
            let area = max(1000.0, img.placement.maxVisualAreaPt2)
            let classMultiplier: Double
            switch img.imageClass {
            case .graphic, .monochromeScan: classMultiplier = 1.6 // Protect crisp text/diagrams
            case .photo, .grayscalePhoto: classMultiplier = 1.0
            case .softMask: classMultiplier = 0.8
            }
            return sqrt(area) * classMultiplier
        }

        func currentEstimatedBytes() -> Int {
            var imgSum = 0
            for i in 0..<images.count where !frontiers[i].isEmpty {
                let c = frontiers[i][selectedIdx[i]]
                imgSum += c.dropSoftMask ? 0 : c.byteCount
            }
            return fixedOverheadBytes + imgSum
        }

        // Small 1.5% safety margin for PDF serialization overhead fluctuations
        let effectiveTarget = max(1024, Int(Double(targetBytes) * 0.985))

        // Greedy Lagrangian step: always take the step with minimum marginal weighted distortion per byte saved
        var estBytes = currentEstimatedBytes()
        while estBytes > effectiveTarget {
            var bestImageIdx: Int? = nil
            var bestSlope = Double.infinity

            for i in 0..<images.count {
                let f = frontiers[i]
                let curIdx = selectedIdx[i]
                guard curIdx + 1 < f.count else { continue }
                let cur = f[curIdx]
                let next = f[curIdx + 1]
                let savedBytes = cur.byteCount - next.byteCount
                guard savedBytes > 0 else { continue }
                let deltaDist = max(1e-6, (1.0 - next.ssim) - (1.0 - cur.ssim))
                let slope = (weights[i] * deltaDist) / Double(savedBytes)
                if slope < bestSlope {
                    bestSlope = slope
                    bestImageIdx = i
                }
            }

            guard let chosenI = bestImageIdx else { break }
            let cur = frontiers[chosenI][selectedIdx[chosenI]]
            let next = frontiers[chosenI][selectedIdx[chosenI] + 1]
            selectedIdx[chosenI] += 1
            estBytes -= (cur.byteCount - next.byteCount)
        }

        var chosen: [Int: PDFImageCandidate] = [:]
        chosen.reserveCapacity(images.count)
        for i in 0..<images.count where !frontiers[i].isEmpty {
            chosen[images[i].objectNumber] = frontiers[i][selectedIdx[i]]
        }

        let achieved = estBytes <= targetBytes
        let warning: String?
        if !achieved {
            if fixedOverheadBytes >= targetBytes {
                warning = L(
                    "Le texte, les polices et les vecteurs pèsent déjà \(PDFOptimizationReport.formatByteCount(fixedOverheadBytes)) (au-dessus de la cible de \(PDFOptimizationReport.formatByteCount(targetBytes))).",
                    "Text, fonts, and vectors already weigh \(PDFOptimizationReport.formatByteCount(fixedOverheadBytes)) (above the \(PDFOptimizationReport.formatByteCount(targetBytes)) target)."
                )
            } else {
                warning = L(
                    "Plancher de qualité atteint à ~\(PDFOptimizationReport.formatByteCount(estBytes)) pour une cible de \(PDFOptimizationReport.formatByteCount(targetBytes)).",
                    "Quality floor reached at ~\(PDFOptimizationReport.formatByteCount(estBytes)) for a \(PDFOptimizationReport.formatByteCount(targetBytes)) target."
                )
            }
        } else {
            warning = nil
        }

        return (chosen, achieved, warning)
    }

    // MARK: - Preview Decoding Helper

    private static func decodeCandidateForPreview(_ cand: PDFImageCandidate) -> [UInt8]? {
        if cand.filterValue == .name("DCTDecode") {
            guard let src = CGImageSourceCreateWithData(cand.streamData as CFData, nil),
                  let cgImg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
            return PDFImageAnalyzer.renderCGImageToSRGBRGBA(cgImg, width: cand.width, height: cand.height)
        }
        // Flate candidates
        let tempGraph = PDFObjectGraph(objects: [:], trailer: [:])
        var dict: [String: PDFValue] = [:]
        if let f = cand.filterValue { dict["Filter"] = f }
        if let dp = cand.decodeParmsValue { dict["DecodeParms"] = dp }
        guard let decoded = tempGraph.decodeStreamData(dict: dict, rawData: cand.streamData) else { return nil }

        let count = cand.width * cand.height
        if cand.colorSpaceValue == .name("DeviceGray") && cand.bitsPerComponent == 8 && decoded.count >= count {
            var out = [UInt8](repeating: 255, count: count * 4)
            decoded.withUnsafeBytes { ptr in
                let src = ptr.bindMemory(to: UInt8.self)
                for i in 0..<count {
                    let g = src[i]
                    let o = i * 4
                    out[o] = g; out[o + 1] = g; out[o + 2] = g; out[o + 3] = 255
                }
            }
            return out
        }
        if cand.colorSpaceValue == .name("DeviceGray") && cand.bitsPerComponent == 1 {
            let rowBytes = (cand.width + 7) / 8
            guard decoded.count >= rowBytes * cand.height else { return nil }
            var out = [UInt8](repeating: 255, count: count * 4)
            decoded.withUnsafeBytes { ptr in
                let src = ptr.bindMemory(to: UInt8.self)
                for y in 0..<cand.height {
                    let rOff = y * rowBytes
                    for x in 0..<cand.width {
                        let bit = (src[rOff + (x >> 3)] >> (7 - (x & 7))) & 1
                        let v: UInt8 = bit == 1 ? 255 : 0
                        let o = (y * cand.width + x) * 4
                        out[o] = v; out[o + 1] = v; out[o + 2] = v; out[o + 3] = 255
                    }
                }
            }
            return out
        }
        if cand.colorSpaceValue == .name("DeviceRGB") && cand.bitsPerComponent == 8 && decoded.count >= count * 3 {
            var out = [UInt8](repeating: 255, count: count * 4)
            decoded.withUnsafeBytes { ptr in
                let src = ptr.bindMemory(to: UInt8.self)
                for i in 0..<count {
                    let s = i * 3
                    let o = i * 4
                    out[o] = src[s]; out[o + 1] = src[s + 1]; out[o + 2] = src[s + 2]; out[o + 3] = 255
                }
            }
            return out
        }
        if case .array(let arr) = cand.colorSpaceValue, arr.count >= 4, arr[0] == .name("Indexed"),
           case .hexString(let lutData) = arr[3] {
            let lut = [UInt8](lutData)
            let pixelsPerByte = 8 / max(1, cand.bitsPerComponent)
            let rowBytes = (cand.width + pixelsPerByte - 1) / pixelsPerByte
            let mask = UInt8((1 << cand.bitsPerComponent) - 1)
            guard decoded.count >= rowBytes * cand.height else { return nil }
            var out = [UInt8](repeating: 255, count: count * 4)
            decoded.withUnsafeBytes { ptr in
                let src = ptr.bindMemory(to: UInt8.self)
                for y in 0..<cand.height {
                    let rOff = y * rowBytes
                    for x in 0..<cand.width {
                        let byte = src[rOff + (x / pixelsPerByte)]
                        let shift = 8 - cand.bitsPerComponent - ((x % pixelsPerByte) * cand.bitsPerComponent)
                        let idx = Int((byte >> shift) & mask)
                        let o = (y * cand.width + x) * 4
                        if idx * 3 + 2 < lut.count {
                            out[o] = lut[idx * 3]
                            out[o + 1] = lut[idx * 3 + 1]
                            out[o + 2] = lut[idx * 3 + 2]
                        }
                        out[o + 3] = 255
                    }
                }
            }
            return out
        }
        return nil
    }
}
