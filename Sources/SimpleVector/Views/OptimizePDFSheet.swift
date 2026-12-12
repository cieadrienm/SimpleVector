import AppKit
import SimpleVectorCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - PDF Optimization Studio Sheet

struct OptimizePDFSheet: View {
    @Bindable var model: AppModel
    let initialResult: PDFOptimizationResult?

    @State private var options: PDFOptimizationOptions = .forPreset(.balanced)
    @State private var targetSizeMBText: String = "5"
    @State private var showExpert: Bool = false
    @State private var isRunning: Bool = false
    @State private var result: PDFOptimizationResult? = nil
    @State private var errorMessage: String? = nil
    @State private var selectedImageID: Int? = nil
    @State private var curtainPosition: Double = 0.5
    @State private var runTask: Task<Void, Never>? = nil

    init(model: AppModel, initialResult: PDFOptimizationResult? = nil) {
        self.model = model
        self.initialResult = initialResult
        self._result = State(initialValue: initialResult)
        self._selectedImageID = State(initialValue: initialResult?.report.imageReports.first?.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerBar

            if let report = result?.report {
                breakdownBar(report: report)
            }

            HStack(alignment: .top, spacing: 14) {
                leftControlsColumn
                    .frame(width: 310)

                Rectangle()
                    .fill(Theme.separator.swiftUI)
                    .frame(width: 1)

                rightAuditColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxHeight: .infinity)

            Rectangle()
                .fill(Theme.separator.swiftUI)
                .frame(height: 1)

            footerBar
        }
        .padding(18)
        .frame(width: 920, height: 640)
        .background(Theme.panel.swiftUI)
        .preferredColorScheme(.dark)
        .onAppear {
            if let initialResult {
                self.result = initialResult
                self.selectedImageID = initialResult.report.imageReports.first?.id
            } else {
                triggerOptimization()
            }
        }
        .onDisappear {
            runTask?.cancel()
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.right.and.arrow.up.left.square.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(Theme.accent.swiftUI)
                    Text(L("Alléger / Optimiser le PDF", "Optimize / Reduce PDF Size"))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.text.swiftUI)
                }
                Text(L(
                    "Chirurgie directe du graphe PDF, analyse sémantique des images et allocation perceptuelle SSIM.",
                    "Direct PDF object-graph surgery, content-aware image analysis, and SSIM perceptual bit allocation."
                ))
                .font(.system(size: 11))
                .foregroundStyle(Theme.textDim.swiftUI)
            }

            Spacer()

            if isRunning {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(L("Analyse & optimisation…", "Analyzing & optimizing…"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.accent.swiftUI)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.accent.swiftUI.opacity(0.12)))
            } else if let rep = result?.report {
                HStack(spacing: 8) {
                    VStack(alignment: .trailing, spacing: 1) {
                        HStack(spacing: 5) {
                            Text(PDFOptimizationReport.formatByteCount(rep.originalBytes))
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(Theme.textDim.swiftUI)
                            Image(systemName: "arrow.right")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(Theme.textFaint.swiftUI)
                            Text(PDFOptimizationReport.formatByteCount(rep.optimizedBytes))
                                .font(.system(size: 13, weight: .bold, design: .monospaced))
                                .foregroundStyle(Theme.alive.swiftUI)
                        }
                        Text(String(format: "−%.1f %% · %d pages · SSIM %.3f", max(0, rep.savingsPercent), rep.pageCount, rep.averageSSIM))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Theme.textDim.swiftUI)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.lane.swiftUI))
                }
            }
        }
    }

    // MARK: - Stacked Size Breakdown Bar

    private func breakdownBar(report: PDFOptimizationReport) -> some View {
        let before = report.breakdownBefore
        let after = report.breakdownAfter
        let maxTotal = max(1, max(before.totalBytes, after.totalBytes))

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                breakdownRow(label: L("Avant", "Before"), breakdown: before, scaleMax: maxTotal)
                breakdownRow(label: L("Après", "After"), breakdown: after, scaleMax: maxTotal)
            }

            HStack(spacing: 12) {
                legendDot(color: Theme.accent.swiftUI, title: L("Images", "Images"), bytes: after.imagesBytes)
                legendDot(color: Theme.danger.swiftUI, title: L("Données privées", "Private data"), bytes: after.privateAppDataBytes)
                legendDot(color: Theme.osc.swiftUI, title: L("Polices", "Fonts"), bytes: after.fontsBytes)
                legendDot(color: Theme.tcp.swiftUI, title: L("Vecteurs", "Vectors"), bytes: after.contentStreamsBytes)
                legendDot(color: Theme.alive.swiftUI, title: L("ICC / Méta", "ICC / Meta"), bytes: after.iccAndColorBytes + after.metadataAndThumbsBytes)
                legendDot(color: Color.white.opacity(0.28), title: L("Structure", "Structure"), bytes: after.structureOverheadBytes)
                Spacer()
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 7).fill(Theme.lane.swiftUI))
    }

    private func breakdownRow(label: String, breakdown: PDFSizeBreakdown, scaleMax: Int) -> some View {
        let segments: [(Color, Int)] = [
            (Theme.accent.swiftUI, breakdown.imagesBytes),
            (Theme.danger.swiftUI, breakdown.privateAppDataBytes),
            (Theme.osc.swiftUI, breakdown.fontsBytes),
            (Theme.tcp.swiftUI, breakdown.contentStreamsBytes),
            (Theme.alive.swiftUI, breakdown.iccAndColorBytes + breakdown.metadataAndThumbsBytes),
            (Color.white.opacity(0.28), breakdown.structureOverheadBytes),
        ]

        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(label)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.textDim.swiftUI)
                Spacer()
                Text(PDFOptimizationReport.formatByteCount(breakdown.totalBytes))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.text.swiftUI)
            }
            GeometryReader { geo in
                let totalW = max(1, geo.size.width)
                let usedW = totalW * CGFloat(breakdown.totalBytes) / CGFloat(scaleMax)
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.white.opacity(0.05))
                    HStack(spacing: 0.5) {
                        ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                            if seg.1 > 0 {
                                let w = max(1.5, usedW * CGFloat(seg.1) / CGFloat(max(1, breakdown.totalBytes)))
                                Rectangle()
                                    .fill(seg.0)
                                    .frame(width: w)
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 3))
                }
            }
            .frame(height: 8)
        }
    }

    private func legendDot(color: Color, title: String, bytes: Int) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text("\(title) \(PDFOptimizationReport.formatByteCount(bytes))")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(Theme.textDim.swiftUI)
        }
    }

    // MARK: - Left Column (Presets, Target Size, Expert Controls)

    private var leftControlsColumn: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(L("Stratégie d'allègement", "Optimization Strategy"))

                VStack(spacing: 4) {
                    ForEach([PDFOptimizationPreset.lossless, .balanced, .web, .targetSize]) { preset in
                        let active = options.preset == preset
                        Button {
                            applyPreset(preset)
                        } label: {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: active ? "largecircle.fill.circle" : "circle")
                                    .font(.system(size: 12))
                                    .foregroundStyle(active ? Theme.accent.swiftUI : Theme.textFaint.swiftUI)
                                    .padding(.top, 1)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(preset.label)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(Theme.text.swiftUI)
                                    Text(preset.detail)
                                        .font(.system(size: 10))
                                        .foregroundStyle(Theme.textDim.swiftUI)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(7)
                            .background(RoundedRectangle(cornerRadius: 6).fill(active ? Theme.laneSelected.swiftUI : Color.white.opacity(0.02)))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                // Target Size Selector
                if options.preset == .targetSize {
                    VStack(alignment: .leading, spacing: 8) {
                        SectionHeader(L("Taille cible maximale", "Maximum Target Size"))
                        HStack(spacing: 5) {
                            ForEach([1.0, 2.0, 5.0, 10.0], id: \.self) { mb in
                                let bytes = Int(mb * 1024 * 1024)
                                let isSelected = options.targetSizeBytes == bytes
                                Button {
                                    targetSizeMBText = mb == floor(mb) ? "\(Int(mb))" : String(format: "%.1f", mb)
                                    options.targetSizeBytes = bytes
                                    triggerOptimization()
                                } label: {
                                    Text("\(Int(mb)) Mo")
                                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(isSelected ? Theme.background.swiftUI : Theme.text.swiftUI)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(RoundedRectangle(cornerRadius: 5).fill(isSelected ? Theme.accent.swiftUI : Color.white.opacity(0.07)))
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        HStack(spacing: 6) {
                            Text(L("Libre :", "Custom:"))
                                .font(.system(size: 10.5))
                                .foregroundStyle(Theme.textDim.swiftUI)
                            TextField("5", text: $targetSizeMBText)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11, design: .monospaced))
                                .frame(width: 68)
                                .onSubmit { applyCustomTargetMB() }
                            Text("Mo")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Theme.textDim.swiftUI)
                            Spacer()
                            TextButton(title: L("Appliquer", "Apply"), symbol: "scope", compact: true) {
                                applyCustomTargetMB()
                            }
                        }
                    }
                    .padding(9)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.lane.swiftUI))
                }

                // Collapsible Expert Options
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) { showExpert.toggle() }
                    } label: {
                        HStack {
                            Image(systemName: showExpert ? "chevron.down" : "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Theme.accent.swiftUI)
                            Text(L("Réglages experts", "Expert Settings"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Theme.text.swiftUI)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if showExpert {
                        VStack(alignment: .leading, spacing: 8) {
                            if options.preset != .lossless && options.preset != .targetSize {
                                sliderRow(
                                    title: L("Photos max DPI", "Photos max DPI"),
                                    value: $options.photoMaxDPI,
                                    range: 72...300,
                                    step: 10,
                                    format: { "\(Int(round($0))) DPI" }
                                )
                                sliderRow(
                                    title: L("Qualité JPEG", "JPEG quality"),
                                    value: $options.photoJPEGQuality,
                                    range: 0.50...0.95,
                                    step: 0.02,
                                    format: { "\(Int(round($0 * 100))) %" }
                                )
                            }

                            Toggle(L("Graphiques & captures sans perte", "Lossless graphics & screenshots"), isOn: $options.preserveGraphicsLossless)
                                .font(.system(size: 10.5))
                            Toggle(L("Scans N&B en monochrome 1 bit", "1-bit monochrome for B&W scans"), isOn: $options.allowMonochrome1Bit)
                                .font(.system(size: 10.5))
                            Toggle(L("Faux RGB → Niveaux de gris", "Fake RGB → Grayscale"), isOn: $options.convertFakeRGBToGray)
                                .font(.system(size: 10.5))
                            Toggle(L("Convertir CMYK → sRGB", "Convert CMYK → sRGB"), isOn: $options.convertCMYKToSRGB)
                                .font(.system(size: 10.5))
                            Toggle(L("Retirer données privées (Illustrator/PS)", "Strip private data (Illustrator/PS)"), isOn: $options.stripPrivateAppData)
                                .font(.system(size: 10.5))
                            Toggle(L("Dédupliquer flux identiques (SHA-256)", "Deduplicate identical streams (SHA-256)"), isOn: $options.deduplicateStreams)
                                .font(.system(size: 10.5))
                            Toggle(L("Flux d'objets PDF 1.5 (/ObjStm)", "PDF 1.5 Object Streams (/ObjStm)"), isOn: $options.useObjectStreams)
                                .font(.system(size: 10.5))

                            HStack {
                                Spacer()
                                TextButton(title: L("Recalculer", "Recalculate"), symbol: "arrow.clockwise", compact: true) {
                                    options.preset = options.preset == .targetSize ? .targetSize : .custom
                                    triggerOptimization()
                                }
                            }
                        }
                        .padding(.top, 4)
                    }
                }
                .padding(9)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.lane.swiftUI))
            }
            .padding(.trailing, 4)
        }
    }

    private func sliderRow(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        format: @escaping (Double) -> String
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.textDim.swiftUI)
                Spacer()
                Text(format(value.wrappedValue))
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.accent.swiftUI)
            }
            Slider(value: value, in: range, step: step)
                .controlSize(.small)
        }
    }

    // MARK: - Right Column (Before/After Curtain + Image Audit Table)

    private var rightAuditColumn: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Before / After visual curtain preview
            if let rep = result?.report, !rep.imageReports.isEmpty {
                let selectedRep = rep.imageReports.first(where: { $0.id == selectedImageID }) ?? rep.imageReports[0]
                beforeAfterPreviewCard(imageReport: selectedRep)
            }

            SectionHeader(L("Analyse détaillée par image", "Per-Image Audit")) {
                if let rep = result?.report {
                    Chip(
                        text: L("\(rep.imageReports.count) images", "\(rep.imageReports.count) images"),
                        tint: Theme.tcp.swiftUI
                    )
                }
            }

            if let err = errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.danger.swiftUI)
                    Text(err)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.text.swiftUI)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.danger.swiftUI.opacity(0.14)))
            } else if let rep = result?.report, rep.imageReports.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(Theme.alive.swiftUI)
                    Text(L("Document 100 % vectoriel (aucune image bitmap)", "100% vector document (no raster images)"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.text.swiftUI)
                    Text(L(
                        "L'optimisation structurelle sans perte nettoie les flux, doublons et objets PDF sans altérer aucun tracé.",
                        "Lossless structural optimization cleans streams, duplicates, and PDF objects without altering any vector path."
                    ))
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.textDim.swiftUI)
                    .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(20)
                .background(RoundedRectangle(cornerRadius: 7).fill(Theme.lane.swiftUI))
            } else if let rep = result?.report {
                // Use ScrollView + LazyVStack (SimpleFamily G101: renders properly in offscreen snapshots)
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(rep.imageReports) { imgRep in
                            imageAuditRow(imgRep, selected: (selectedImageID ?? rep.imageReports.first?.id) == imgRep.id)
                        }
                    }
                    .padding(.trailing, 4)
                }
            } else {
                Spacer()
            }
        }
    }

    private func beforeAfterPreviewCard(imageReport: PDFImageReport) -> some View {
        let pair = result?.previewPairs[imageReport.id]
        let origNS = pair.flatMap { NSImage(data: $0.originalPNG) }
        let optNS = pair.flatMap { NSImage(data: $0.optimizedPNG) }

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L("Comparateur Avant / Après", "Before / After Comparator"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Theme.textDim.swiftUI)
                Chip(text: imageReport.imageClass.label, tint: badgeColor(for: imageReport.imageClass))
                Spacer()
                Text(imageReport.strategyNote)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textDim.swiftUI)
                    .lineLimit(1)
            }

            if let origNS, let optNS {
                GeometryReader { geo in
                    let w = max(1, geo.size.width)
                    let h = max(1, geo.size.height)
                    let splitX = w * CGFloat(curtainPosition)
                    ZStack(alignment: .leading) {
                        Color.black.opacity(0.45)

                        Image(nsImage: optNS)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: w, height: h)

                        Image(nsImage: origNS)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: w, height: h)
                            .mask(
                                HStack(spacing: 0) {
                                    Rectangle().frame(width: splitX)
                                    Spacer(minLength: 0)
                                }
                            )

                        // Split divider line
                        Rectangle()
                            .fill(Theme.accent.swiftUI)
                            .frame(width: 1.5, height: h)
                            .offset(x: splitX)

                        // Corner labels
                        VStack {
                            HStack {
                                Text(L("AVANT · \(PDFOptimizationReport.formatByteCount(imageReport.originalBytes))", "BEFORE · \(PDFOptimizationReport.formatByteCount(imageReport.originalBytes))"))
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(Color.black.opacity(0.65))
                                    .foregroundStyle(Theme.text.swiftUI)
                                    .clipShape(RoundedRectangle(cornerRadius: 3))
                                Spacer()
                                Text(L("APRÈS · \(PDFOptimizationReport.formatByteCount(imageReport.optimizedBytes)) · SSIM \(String(format: "%.3f", imageReport.ssim))", "AFTER · \(PDFOptimizationReport.formatByteCount(imageReport.optimizedBytes)) · SSIM \(String(format: "%.3f", imageReport.ssim))"))
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(Color.black.opacity(0.65))
                                    .foregroundStyle(Theme.alive.swiftUI)
                                    .clipShape(RoundedRectangle(cornerRadius: 3))
                            }
                            .padding(6)
                            Spacer()
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { val in
                                curtainPosition = max(0.05, min(0.95, Double(val.location.x / w)))
                            }
                    )
                }
                .frame(height: 155)
            } else {
                HStack {
                    Spacer()
                    Text(L("Aperçu non disponible pour cet objet", "Preview unavailable for this object"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textFaint.swiftUI)
                    Spacer()
                }
                .frame(height: 60)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.25)))
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 7).fill(Theme.lane.swiftUI))
    }

    private func imageAuditRow(_ rep: PDFImageReport, selected: Bool) -> some View {
        let pagesLabel = rep.pageIndices.isEmpty
            ? "—"
            : "p." + rep.pageIndices.prefix(3).map(String.init).joined(separator: ",")
        let dpiStr: String
        if let beforeDPI = rep.effectiveDPI, let afterDPI = rep.targetDPI {
            dpiStr = "\(Int(round(beforeDPI)))→\(Int(round(afterDPI))) DPI"
        } else {
            dpiStr = "\(rep.originalWidth)×\(rep.originalHeight)"
        }

        return Button {
            selectedImageID = rep.id
        } label: {
            HStack(spacing: 8) {
                Chip(text: rep.imageClass.label, tint: badgeColor(for: rep.imageClass))
                    .frame(width: 112, alignment: .leading)

                VStack(alignment: .leading, spacing: 1) {
                    Text("\(pagesLabel) · \(dpiStr) · \(rep.optimizedCodec)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Theme.text.swiftUI)
                        .lineLimit(1)
                    Text(rep.strategyNote)
                        .font(.system(size: 9.5))
                        .foregroundStyle(Theme.textDim.swiftUI)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                VStack(alignment: .trailing, spacing: 1) {
                    Text("\(PDFOptimizationReport.formatByteCount(rep.originalBytes)) → \(PDFOptimizationReport.formatByteCount(rep.optimizedBytes))")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(rep.savedBytes > 0 ? Theme.alive.swiftUI : Theme.textDim.swiftUI)
                    Text(String(format: "−%.0f %% · SSIM %.3f", max(0, rep.savingsPercent), rep.ssim))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(rep.ssim >= 0.96 ? Theme.textDim.swiftUI : Theme.accent.swiftUI)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Theme.laneSelected.swiftUI : Color.white.opacity(0.025)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func badgeColor(for cls: PDFImageClass) -> Color {
        switch cls {
        case .photo: return Theme.accent.swiftUI
        case .graphic: return Theme.tcp.swiftUI
        case .monochromeScan: return Theme.alive.swiftUI
        case .grayscalePhoto: return Theme.osc.swiftUI
        case .softMask: return Color.white.opacity(0.45)
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 10) {
            if let warn = result?.report.warningMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.accent.swiftUI)
                    Text(warn)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.accent.swiftUI)
                        .lineLimit(2)
                }
            } else if let rep = result?.report {
                let details = [
                    rep.strippedPrivateDataCount > 0 ? L("\(rep.strippedPrivateDataCount) bloc(s) privé(s) retiré(s)", "\(rep.strippedPrivateDataCount) private block(s) stripped") : nil,
                    rep.deduplicatedObjectsCount > 0 ? L("\(rep.deduplicatedObjectsCount) doublon(s) fusionné(s)", "\(rep.deduplicatedObjectsCount) duplicate(s) merged") : nil,
                    String(format: "%.2f s", rep.elapsedSeconds),
                ].compactMap { $0 }.joined(separator: " · ")

                Text(details)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Theme.textDim.swiftUI)
            }

            Spacer()

            Button(L("Fermer", "Close")) {
                model.showOptimizePDFSheet = false
            }
            .keyboardShortcut(.cancelAction)

            TextButton(
                title: L("Enregistrer le PDF allégé…", "Save Optimized PDF…"),
                symbol: "square.and.arrow.down",
                prominent: true,
                disabled: result == nil || isRunning
            ) {
                if let data = result?.data {
                    model.saveOptimizedPDFPanel(data: data)
                }
            }
            .keyboardShortcut(.defaultAction)
        }
    }

    // MARK: - Actions

    private func applyPreset(_ preset: PDFOptimizationPreset) {
        let targetBytes = preset == .targetSize ? parseTargetBytes() : nil
        options = .forPreset(preset, targetSizeBytes: targetBytes)
        triggerOptimization()
    }

    private func applyCustomTargetMB() {
        options.preset = .targetSize
        options.targetSizeBytes = parseTargetBytes()
        triggerOptimization()
    }

    private func parseTargetBytes() -> Int {
        let normalized = targetSizeMBText.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)
        let mb = max(0.1, Double(normalized) ?? 5.0)
        return Int(round(mb * 1024.0 * 1024.0))
    }

    private func triggerOptimization() {
        runTask?.cancel()
        isRunning = true
        errorMessage = nil

        let currentOptions = options
        let sourceDataResult: Result<Data, Error>
        do {
            sourceDataResult = .success(try model.sourcePDFDataForOptimization())
        } catch {
            sourceDataResult = .failure(error)
        }

        runTask = Task.detached(priority: .userInitiated) {
            do {
                let sourceData = try sourceDataResult.get()
                let optResult = try PDFOptimizer.optimize(
                    data: sourceData,
                    options: currentOptions,
                    generatePreviews: true
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.result = optResult
                    if self.selectedImageID == nil || !optResult.report.imageReports.contains(where: { $0.id == self.selectedImageID }) {
                        self.selectedImageID = optResult.report.imageReports.first?.id
                    }
                    self.isRunning = false
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.isRunning = false
                }
            }
        }
    }
}
