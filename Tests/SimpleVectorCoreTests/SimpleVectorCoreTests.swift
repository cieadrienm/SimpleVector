import Foundation
import Testing
@testable import SimpleVectorCore

@Suite("SimpleVectorCore Tests")
struct SimpleVectorCoreTests {

    @Test("PDF generation, import, editable text extraction, and masking")
    func testPDFTextExtractionAndMasking() throws {
        let rawPDF = try SyntheticDocument.generateSampleRawPDFData()
        #expect(rawPDF.count > 1000)

        var doc = try PDFCodec.importPDF(data: rawPDF, title: "Contrat Test")
        #expect(doc.pages.count == 2)
        #expect(doc.pdfTextElementCount >= 10)
        #expect(doc.modifiedPDFTextCount == 0)

        // Modify the first extracted PDF text block
        let firstTextID = try #require(doc.pages[0].elements.first?.id)
        VectorOperations.updateElement(id: firstTextID, onPage: 0, in: &doc) { el in
            if case .text(var t) = el.kind {
                t.text = "TEXTE REMPLACÉ VECTORIEL"
                el.kind = .text(t)
            }
        }
        #expect(doc.modifiedPDFTextCount == 1)
        #expect(doc.pages[0].activeMaskRects.count == 1)

        // Export back to multi-page vector PDF and verify re-import
        let exportedPDF = try PDFCodec.exportPDF(document: doc)
        let reimported = try PDFCodec.importPDF(data: exportedPDF, title: "Reimported")
        #expect(reimported.pages.count == 2)
    }

    @Test("PDF text editing preserves font, gray box background mask, and multi-column layout without white artifacts")
    func testPDFGrayBoxMaskAndFontPreservation() throws {
        // Create a single-page PDF with a gray box (#EBEBEB) on the left containing Verdana 9pt lines,
        // a right-column date on the same horizontal row, and a blue header.
        var pagePage = VectorPage(title: "Courrier Test", width: 595.28, height: 841.89)
        pagePage.elements.append(VectorElement(
            name: "Encadré gris",
            kind: .shape(ShapePayload(shapeType: .rectangle)),
            frame: VectorRect(x: 42, y: 180, width: 220, height: 110),
            style: VectorStyle(strokeColorHex: nil, fillColorHex: "#EBEBEB", strokeWidth: 0)
        ))
        pagePage.elements.append(VectorElement(
            name: "Siret",
            kind: .text(TextPayload(text: "N° Siret : 81210337200015", fontFamily: "Verdana", postScriptFontName: "Verdana", fontSize: 9.0)),
            frame: VectorRect(x: 52, y: 232, width: 170, height: 12),
            style: VectorStyle(strokeColorHex: nil, fillColorHex: "#111317", strokeWidth: 0)
        ))
        pagePage.elements.append(VectorElement(
            name: "Compte",
            kind: .text(TextPayload(text: "N° Compte : 748 7200283419", fontFamily: "Verdana", postScriptFontName: "Verdana", fontSize: 9.0)),
            frame: VectorRect(x: 52, y: 246, width: 175, height: 12),
            style: VectorStyle(strokeColorHex: nil, fillColorHex: "#111317", strokeWidth: 0)
        ))
        pagePage.elements.append(VectorElement(
            name: "Date droite",
            kind: .text(TextPayload(text: "Limoges, le 27 avril 2026", fontFamily: "Verdana", postScriptFontName: "Verdana", fontSize: 9.5)),
            frame: VectorRect(x: 410, y: 246, width: 145, height: 12),
            style: VectorStyle(strokeColorHex: nil, fillColorHex: "#111317", strokeWidth: 0)
        ))
        pagePage.elements.append(VectorElement(
            name: "Objet bleu",
            kind: .text(TextPayload(text: "Objet : revenus - demande de déclaration", fontFamily: "Verdana", postScriptFontName: "Verdana-Bold", fontSize: 10.5, isBold: true)),
            frame: VectorRect(x: 44, y: 312, width: 280, height: 14),
            style: VectorStyle(strokeColorHex: nil, fillColorHex: "#004687", strokeWidth: 0)
        ))

        let sourceDoc = VectorDocument(title: "Source", pages: [pagePage])
        let rawPDFData = try PDFCodec.exportPDF(document: sourceDoc)

        var imported = try PDFCodec.importPDF(data: rawPDFData, title: "Imported")
        #expect(imported.modifiedPDFTextCount == 0)

        let siretEl = try #require(imported.pages[0].elements.first {
            if case .text(let t) = $0.kind { return t.text.contains("81210337200015") }
            return false
        })
        let compteEl = try #require(imported.pages[0].elements.first {
            if case .text(let t) = $0.kind { return t.text.contains("748 7200283419") }
            return false
        })

        // Verify exact horizontal alignment (no Left Side Bearing double-shift)
        #expect(abs(compteEl.frame.x - siretEl.frame.x) < 0.05)
        #expect(abs(compteEl.frame.x - 52.0) < 0.05)

        // Verify multi-column separation: "Limoges" must NOT be merged into "N° Compte"
        if case .text(let t) = compteEl.kind {
            #expect(!t.text.contains("Limoges"))
            #expect(t.fontFamily == "Verdana")
            #expect(abs(t.fontSize - 9.0) < 0.8)
            // Verify sampled mask color is gray (~#EBEBEB), NOT white (#FFFFFF)
            #expect(t.maskColorHex != "#FFFFFF")
            let maskRGB = try #require(RGBAColor(hex: t.maskColorHex))
            #expect(abs(maskRGB.r - 0.92) < 0.05)
            #expect(abs(maskRGB.g - 0.92) < 0.05)
            #expect(abs(maskRGB.b - 0.92) < 0.05)
        }

        // Edit "N° Compte : 748 7200283419" -> "N° Compte : 748 7200283419 essai"
        VectorOperations.updateElement(id: compteEl.id, onPage: 0, in: &imported) { el in
            if case .text(var t) = el.kind {
                t.text = "N° Compte : 748 7200283419 essai"
                el.kind = .text(t)
                PDFCodec.updateTextFrameForEditedContent(&el)
            }
        }
        #expect(imported.modifiedPDFTextCount == 1)
        #expect(imported.pages[0].activeMaskRects.count == 1)
        #expect(imported.pages[0].activeMaskRects[0].colorHex != "#FFFFFF")
    }

    @Test("Vertical ink band segmentation isolates closely-spaced headings from body lines below")
    func testCloselySpacedHeadingDoesNotBleedIntoBodyLine() throws {
        var page = VectorPage(title: "Canva Layout Test", width: 595.5, height: 906.75, backgroundColorHex: "#F4F2ED")
        page.elements.append(VectorElement(
            name: "Heading",
            kind: .text(TextPayload(text: "PLINTHES", fontFamily: "Helvetica Neue", postScriptFontName: "HelveticaNeue-Bold", fontSize: 16.87, isBold: true)),
            frame: VectorRect(x: 205.41, y: 339.5, width: 85.0, height: 12.0),
            style: VectorStyle(strokeColorHex: nil, fillColorHex: "#5A5851", strokeWidth: 0)
        ))
        page.elements.append(VectorElement(
            name: "Body Line 1",
            kind: .text(TextPayload(text: "Les plinthes sont vendues en 220 cm.", fontFamily: "Helvetica Neue", postScriptFontName: "HelveticaNeue", fontSize: 8.6)),
            frame: VectorRect(x: 205.41, y: 356.0, width: 200.0, height: 8.0),
            style: VectorStyle(strokeColorHex: nil, fillColorHex: "#5A5851", strokeWidth: 0)
        ))

        let rawPDFData = try PDFCodec.exportPDF(document: VectorDocument(title: "Canva", pages: [page]))
        var imported = try PDFCodec.importPDF(data: rawPDFData, title: "ImportedCanva")

        let headingEl = try #require(imported.pages[0].elements.first {
            if case .text(let t) = $0.kind { return t.text == "PLINTHES" }
            return false
        })
        let bodyEl = try #require(imported.pages[0].elements.first {
            if case .text(let t) = $0.kind { return t.text.contains("Les plinthes sont") }
            return false
        })

        // Heading tight frame must not overlap the body line below it
        #expect(headingEl.frame.maxY < bodyEl.frame.minY)

        // Edit heading and verify its active mask rect stays strictly above the body line
        VectorOperations.updateElement(id: headingEl.id, onPage: 0, in: &imported) { el in
            if case .text(var t) = el.kind {
                t.text = "PLINTHES DE LA MORT"
                el.kind = .text(t)
                PDFCodec.updateTextFrameForEditedContent(&el)
            }
        }
        let maskRect = try #require(imported.pages[0].activeMaskRects.first?.rect)
        #expect(maskRect.maxY < bodyEl.frame.minY)
    }

    @Test("SVG multi-page export and re-import round-trip")
    func testSVGRoundTrip() throws {
        let doc = SyntheticDocument.makeStageContractAndPlot()
        #expect(doc.pages.count == 3)

        let svg = SVGCodec.exportSVG(document: doc)
        #expect(svg.contains("<svg"))
        #expect(svg.contains("data-multipage=\"true\""))
        #expect(svg.contains("data-role=\"signature\""))

        let reimported = try SVGCodec.importSVG(string: svg, title: "SVG Roundtrip")
        #expect(reimported.pages.count == 3)
        #expect(reimported.signatureCount >= 1)
    }

    @Test("Multipage operations and Undo/Redo history")
    func testMultipageOperationsAndHistory() {
        var doc = VectorDocument(title: "Test", pages: [VectorPage(title: "Page 1")])
        var history = VectorDocumentHistory()

        history.record(doc)
        let newIdx = VectorOperations.addPage(to: &doc, preset: .a4Landscape)
        #expect(newIdx == 1)
        #expect(doc.pages.count == 2)

        if let prev = history.undo(current: doc) {
            doc = prev
        }
        #expect(doc.pages.count == 1)

        if let next = history.redo(current: doc) {
            doc = next
        }
        #expect(doc.pages.count == 2)
    }

    @Test("OSC 1.0 codec and SimpleUpdater version comparison")
    func testOSCAndUpdater() {
        let msg = OSCCodec.Message(address: "/simplevector/sign", arguments: [.string("Adrien Mondot"), .int(1)])
        let encoded = OSCCodec.encode(msg)
        let decoded = OSCCodec.decode(encoded)
        #expect(decoded == [msg])

        #expect(SimpleUpdater.isNewer(candidateVersion: "0.2.0", thanVersion: "0.1.0"))
        #expect(!SimpleUpdater.isNewer(candidateVersion: "0.1.0", thanVersion: "0.1.0"))
    }

    @Test("Custom PDF and image signatures and stamps with white paper removal and arbitrary rotation")
    func testCustomSignatureAndStampAssetsAndRotation() throws {
        // Generate a small single-page vector PDF to act as a custom stamp/signature asset
        var stampPage = VectorPage(title: "Stamp", width: 200, height: 100)
        stampPage.elements.append(VectorElement(
            name: "Circle",
            kind: .shape(ShapePayload(shapeType: .ellipse)),
            frame: VectorRect(x: 10, y: 10, width: 180, height: 80),
            style: VectorStyle(strokeColorHex: "#1E3A8A", fillColorHex: nil, strokeWidth: 3.0)
        ))
        let pdfAssetData = try PDFCodec.exportPDF(document: VectorDocument(title: "StampAsset", pages: [stampPage]))
        let pngAssetData = try #require(PDFCodec.renderPagePNG(page: stampPage, scale: 1.0))

        #expect(AssetImageCodec.isPDF(data: pdfAssetData, ext: "pdf"))
        #expect(!AssetImageCodec.isPDF(data: pngAssetData, ext: "png"))

        let cgImg = try #require(AssetImageCodec.renderCGImage(from: pngAssetData, ext: "png", removeWhiteBackground: true))
        #expect(cgImg.width > 10)
        #expect(cgImg.height > 10)

        let sigPreset = SignaturePreset(
            title: "Signature Scannée",
            signerName: "Adrien Mondot",
            caption: "PNG",
            colorHex: "#1E3A8A",
            strokes: [],
            assetData: pngAssetData,
            assetExtension: "png",
            removeWhiteBackground: true
        )
        let sigEl = VectorOperations.makeSignatureElement(preset: sigPreset, at: VectorPoint(x: 400, y: 700), includeDate: false)
        #expect(sigEl.frame.width == 185)

        let stampPreset = StampPreset(
            title: "Tampon Compagnie",
            assetData: pdfAssetData,
            assetExtension: "pdf",
            removeWhiteBackground: true
        )
        var stampEl = VectorOperations.makeCustomStampElement(preset: stampPreset, at: VectorPoint(x: 200, y: 700), rotationDegrees: -18.5)
        #expect(abs(stampEl.rotationDegrees - (-18.5)) < 0.01)
        stampEl.rotationDegrees = 32.5

        var doc = VectorDocument(title: "SignedDoc", pages: [VectorPage(title: "Page 1")])
        VectorOperations.addElement(sigEl, toPage: 0, in: &doc)
        VectorOperations.addElement(stampEl, toPage: 0, in: &doc)

        let exportedPDF = try PDFCodec.exportPDF(document: doc)
        #expect(exportedPDF.count > 1000)
        let exportedSVG = SVGCodec.exportSVG(document: doc)
        #expect(exportedSVG.contains("data:image/png;base64,"))
        #expect(exportedSVG.contains("rotate(32.5"))
    }

    @Test("Root viewBox scaling, nested SVG viewport clipping, and default circle/text coordinates")
    func testNestedSVGViewBoxAndClipRect() throws {
        let svg = """
        <?xml version="1.0" encoding="UTF-8"?>
        <svg xmlns="http://www.w3.org/2000/svg" width="210mm" height="297mm" viewBox="0 0 1050 1485">
          <rect width="1050" height="1485" fill="#F2F0EB"/>
          <svg x="40" y="95" width="970" height="1125" viewBox="-1180 -760 2360 1520">
            <rect x="-2000" y="-2000" width="4000" height="4000" fill="#ECE8DF"/>
            <path d="M-2585 -342L10475 3518" fill="none" stroke="#8CB4C9" stroke-width="18"/>
            <g transform="translate(-397.4, 199.0)">
              <circle r="19" fill="#F4D03F" stroke="#14110F" stroke-width="2.2"/>
              <text y="5" text-anchor="middle" font-size="14" font-weight="800" fill="#14110F">1</text>
            </g>
          </svg>
          <rect x="40" y="95" width="970" height="1125" fill="none" stroke="#14110F" stroke-width="2"/>
          <text x="40" y="58" font-size="34" font-weight="800" fill="#14110F">SENTIERS #6 — CREST</text>
        </svg>
        """
        let doc = try SVGCodec.importSVG(string: svg, title: "Sentiers")
        let page = try #require(doc.pages.first)
        // 210mm x 297mm in points (~595.28 x 841.89)
        #expect(abs(page.width - 595.28) < 0.5)
        #expect(abs(page.height - 841.89) < 0.5)
        #expect(page.backgroundColorHex == "#F2F0EB")

        let rootScale = page.width / 1050.0
        let expectedViewport = VectorRect(
            x: 40.0 * rootScale,
            y: 95.0 * rootScale,
            width: 970.0 * rootScale,
            height: 1125.0 * rootScale
        )

        // The river path inside the nested <svg> must be clipped to the nested <svg> viewport
        let riverPath = try #require(page.elements.first {
            if case .path = $0.kind { return true }
            return false
        })
        let clip = try #require(riverPath.clipRect)
        #expect(abs(clip.x - expectedViewport.x) < 0.5)
        #expect(abs(clip.y - expectedViewport.y) < 0.5)
        #expect(abs(clip.width - expectedViewport.width) < 0.5)
        #expect(abs(clip.height - expectedViewport.height) < 0.5)

        // The pin circle (<circle r="19"/> with omitted cx/cy=0) and label (<text y="5">1</text> with omitted x=0)
        // must share the same horizontal center inside the nested <svg> viewport
        let pinCircle = try #require(page.elements.first {
            if case .shape(let s) = $0.kind { return s.shapeType == .ellipse }
            return false
        })
        let pinLabel = try #require(page.elements.first {
            if case .text(let t) = $0.kind { return t.text == "1" }
            return false
        })
        #expect(abs(pinCircle.frame.midX - pinLabel.frame.midX) < 0.5)
        #expect(expectedViewport.contains(pinCircle.frame.center))

        // Heading outside the nested <svg> must not have a clipRect and must be positioned near the top of the page
        let heading = try #require(page.elements.first {
            if case .text(let t) = $0.kind { return t.text.contains("SENTIERS") }
            return false
        })
        #expect(heading.clipRect == nil)
        #expect(heading.frame.minY < expectedViewport.minY)
    }

    @Test("SVG path parser supports elliptical arcs (A/a), smooth quadratics (T/t), compact decimals, and finite export")
    func testSVGPathArcsSmoothQuadraticAndCompactTokenizer() throws {
        let svg = """
        <?xml version="1.0" encoding="UTF-8"?>
        <svg xmlns="http://www.w3.org/2000/svg" width="200" height="200" viewBox="0 0 200 200">
          <path id="arc" d="M 20 100 A 60 60 0 0 1 140 100" fill="none" stroke="#111317" stroke-width="2"/>
          <path id="smoothQuad" d="M 10 100 Q 35 20 60 100 T 110 100" fill="none" stroke="#111317" stroke-width="2"/>
          <path id="compact" d="M.5.5L10.5.3L20+10" fill="none" stroke="#111317" stroke-width="2"/>
        </svg>
        """
        let doc = try SVGCodec.importSVG(string: svg, title: "ArcTest")
        let page = try #require(doc.pages.first)
        let paths = page.elements.compactMap { el -> (VectorElement, PathPayload)? in
            if case .path(let p) = el.kind { return (el, p) }
            return nil
        }
        #expect(paths.count == 3)

        // Semicircle from (20,100) to (140,100) with r=60 sweeping upward reaches y ≈ 40
        let arcEl = paths[0].0
        #expect(abs(arcEl.frame.minX - 20.0) < 2.0)
        #expect(abs(arcEl.frame.maxX - 140.0) < 2.0)
        #expect(arcEl.frame.minY < 50.0)
        #expect(paths[0].1.subpaths[0].points.count >= 6)

        // Smooth quadratic M 10 100 Q 35 20 60 100 T 110 100 extends past x=100 and dips below y=130
        let quadEl = paths[1].0
        #expect(quadEl.frame.maxX > 108.0)
        #expect(quadEl.frame.maxY > 130.0)

        // Compact tokenizer M.5.5L10.5.3L20+10 must reach (20, 10)
        let compactEl = paths[2].0
        #expect(abs(compactEl.frame.minX - 0.5) < 0.2)
        #expect(abs(compactEl.frame.maxX - 20.0) < 0.5)
        #expect(abs(compactEl.frame.maxY - 10.0) < 0.5)

        // Export must never emit NaN or Inf even if an element carries non-finite coordinates
        var badDoc = VectorDocument(title: "Bad", pages: [VectorPage(title: "P1", width: 200, height: 200)])
        badDoc.pages[0].elements.append(VectorElement(
            name: "Bad",
            kind: .shape(ShapePayload(shapeType: .rectangle)),
            frame: VectorRect(x: .nan, y: .infinity, width: 40, height: 20),
            rotationDegrees: .nan
        ))
        let exported = SVGCodec.exportSVG(document: badDoc)
        #expect(!exported.lowercased().contains("nan"))
        #expect(!exported.lowercased().contains("inf"))
    }

    @Test("Page rotation updates rotationDegrees, clipRect, originalPDFRect, and redactedPDFRects reversibly")
    func testRotatePagePreservesRotationClipAndRedaction() throws {
        let origFrame = VectorRect(x: 100, y: 150, width: 120, height: 40)
        let origClip = VectorRect(x: 50, y: 100, width: 300, height: 200)
        let origRedacted = VectorRect(x: 200, y: 500, width: 80, height: 20)
        var textPayload = TextPayload(text: "Edited", isPDFExtracted: true)
        textPayload.originalPDFText = "Original"
        textPayload.originalPDFRect = origFrame

        let el = VectorElement(
            name: "Rotated",
            kind: .text(textPayload),
            frame: origFrame,
            clipRect: origClip,
            rotationDegrees: 15.0
        )
        var doc = VectorDocument(
            title: "RotTest",
            pages: [VectorPage(title: "P1", width: 600, height: 800, redactedPDFRects: [origRedacted], elements: [el])]
        )

        VectorOperations.rotatePage(in: &doc, at: 0, clockwise: true)
        #expect(abs(doc.pages[0].width - 800.0) < 0.01)
        #expect(abs(doc.pages[0].height - 600.0) < 0.01)

        let rotatedEl = try #require(doc.pages[0].elements.first)
        #expect(abs(rotatedEl.rotationDegrees - 105.0) < 0.01)
        let rotClip = try #require(rotatedEl.clipRect)
        #expect(abs(rotClip.width - origClip.height) < 0.01)
        #expect(abs(rotClip.height - origClip.width) < 0.01)
        #expect(abs(doc.pages[0].redactedPDFRects[0].width - origRedacted.height) < 0.01)
        if case .text(let t) = rotatedEl.kind {
            let rotOrig = try #require(t.originalPDFRect)
            #expect(abs(rotOrig.width - origFrame.height) < 0.01)
        }

        // Rotating back counter-clockwise restores original geometry and angle
        VectorOperations.rotatePage(in: &doc, at: 0, clockwise: false)
        let restoredEl = try #require(doc.pages[0].elements.first)
        #expect(abs(restoredEl.rotationDegrees - 15.0) < 0.01)
        #expect(abs(restoredEl.frame.x - origFrame.x) < 0.01)
        #expect(abs(restoredEl.frame.y - origFrame.y) < 0.01)
        #expect(abs((restoredEl.clipRect?.x ?? -1) - origClip.x) < 0.01)
        #expect(abs((restoredEl.clipRect?.y ?? -1) - origClip.y) < 0.01)
        #expect(abs(doc.pages[0].redactedPDFRects[0].x - origRedacted.x) < 0.01)
        #expect(abs(doc.pages[0].redactedPDFRects[0].y - origRedacted.y) < 0.01)
    }

    @Test("OSCCodec guards NaN/Inf floats and SimpleUpdater supports SemVer pre-releases and atomic rollback")
    func testOSCNaNGuardAndUpdaterPreReleaseSemVer() {
        #expect(OSCCodec.Value.float(.nan).intValue == nil)
        #expect(OSCCodec.Value.float(.infinity).intValue == nil)
        #expect(OSCCodec.Value.float(-.infinity).intValue == nil)
        #expect(OSCCodec.Value.float(.nan).doubleValue == nil)
        #expect(OSCCodec.Value.float(.nan).boolValue == nil)

        #expect(SimpleUpdater.isNewer(candidateVersion: "1.0.0", thanVersion: "1.0.0-beta.1"))
        #expect(!SimpleUpdater.isNewer(candidateVersion: "1.0.0-beta.1", thanVersion: "1.0.0"))
        #expect(SimpleUpdater.isNewer(candidateVersion: "1.0.0-beta.2", thanVersion: "1.0.0-beta.1"))
        #expect(SimpleUpdater.isNewer(candidateVersion: "1.0.0-rc.1", thanVersion: "1.0.0-beta.9"))

        // Atomic swap script must stage + backup + rollback and avoid destructive rm -rf "$DEST"
        let swapScript = SimpleUpdater.makeSwapScript()
        #expect(swapScript.contains("STAGED=\"${DEST}.new\""))
        #expect(swapScript.contains("BACKUP=\"${DEST}.bak\""))
        #expect(swapScript.contains("mv \"$BACKUP\" \"$DEST\""))
        #expect(!swapScript.contains("rm -rf \"$DEST\""))
    }

    @Test("SVG transform matrix, rotate pivot, left-to-right composition, and negative scale")
    func testSVGTransformMatrixPivotOrderAndNegativeScale() throws {
        let svg = """
        <?xml version="1.0" encoding="UTF-8"?>
        <svg xmlns="http://www.w3.org/2000/svg" width="400" height="400" viewBox="0 0 400 400">
          <g transform="scale(2) translate(50, 0)">
            <rect id="orderRect" x="10" y="10" width="20" height="10" fill="#111111"/>
          </g>
          <rect id="pivotRect" x="90" y="40" width="20" height="20" transform="rotate(90 100 50)" fill="#222222"/>
          <rect id="matrixRect" x="0" y="0" width="20" height="10" transform="matrix(2 0 0 3 100 50)" fill="#333333"/>
          <rect id="flippedRect" x="10" y="10" width="40" height="20" transform="translate(200, 0) scale(-1, 1)" fill="#444444"/>
          <polygon id="compactPoly" points="0,0 20-10 40,0" transform="translate(10, 20)" fill="#555555"/>
          <rect id="zeroRect" x="5" y="5" width="0" height="20" fill="#666666"/>
        </svg>
        """
        let doc = try SVGCodec.importSVG(string: svg, title: "TransformTest")
        let page = try #require(doc.pages.first)

        // zeroRect must be skipped; 5 valid elements remain
        #expect(page.elements.count == 5)

        // 1. scale(2) translate(50, 0): SVG applies translate(50,0) first -> x=60, then scale(2) -> x=120, w=40
        let orderRect = page.elements[0]
        #expect(abs(orderRect.frame.x - 120.0) < 0.5)
        #expect(abs(orderRect.frame.y - 20.0) < 0.5)
        #expect(abs(orderRect.frame.width - 40.0) < 0.5)
        #expect(abs(orderRect.frame.height - 20.0) < 0.5)

        // 2. rotate(90 100 50) on rect centered at (100, 50) keeps center at (100, 50) and rotation = 90
        let pivotRect = page.elements[1]
        #expect(abs(pivotRect.frame.midX - 100.0) < 0.5)
        #expect(abs(pivotRect.frame.midY - 50.0) < 0.5)
        #expect(abs(pivotRect.rotationDegrees - 90.0) < 0.5)

        // 3. matrix(2 0 0 3 100 50) -> x=100, y=50, w=40, h=30
        let matrixRect = page.elements[2]
        #expect(abs(matrixRect.frame.x - 100.0) < 0.5)
        #expect(abs(matrixRect.frame.y - 50.0) < 0.5)
        #expect(abs(matrixRect.frame.width - 40.0) < 0.5)
        #expect(abs(matrixRect.frame.height - 30.0) < 0.5)

        // 4. translate(200, 0) scale(-1, 1) on x=10..50 -> reflected x=150..190, positive width=40
        let flippedRect = page.elements[3]
        #expect(abs(flippedRect.frame.x - 150.0) < 0.5)
        #expect(abs(flippedRect.frame.width - 40.0) < 0.5)
        #expect(abs(flippedRect.frame.height - 20.0) < 0.5)

        // 5. Compact polygon points "0,0 20-10 40,0" translated by (10,20) -> x in [10,50], y in [10,20]
        let compactPoly = page.elements[4]
        #expect(abs(compactPoly.frame.minX - 10.0) < 0.5)
        #expect(abs(compactPoly.frame.maxX - 50.0) < 0.5)
        #expect(abs(compactPoly.frame.minY - 10.0) < 0.5)
        #expect(abs(compactPoly.frame.maxY - 20.0) < 0.5)

        // 6. Malformed non-SVG garbage must throw instead of silently returning a blank page
        var didThrow = false
        do {
            _ = try SVGCodec.importSVG(string: "<<<not valid xml at all", title: "Broken")
        } catch {
            didThrow = true
        }
        #expect(didThrow)
    }

    @Test("PDFCodec guards renderPagePNG scale bounds and VectorDocumentHistory bounds both stacks")
    func testPDFRenderScaleGuardAndBoundedHistory() {
        let page = VectorPage(title: "P1", width: 200, height: 100)
        #expect(PDFCodec.renderPagePNG(page: page, scale: 0) == nil)
        #expect(PDFCodec.renderPagePNG(page: page, scale: -2.0) == nil)
        #expect(PDFCodec.renderPagePNG(page: page, scale: .nan) == nil)
        #expect(PDFCodec.renderPagePNG(page: page, scale: 1.0) != nil)

        var history = VectorDocumentHistory(maxDepth: 5)
        var doc = VectorDocument(title: "D0", pages: [page])
        for i in 1...10 {
            history.record(doc)
            doc.title = "D\(i)"
        }
        #expect(history.undoStack.count == 5)
        // Simulate repeated undos beyond cap via manual replay
        for _ in 0..<5 {
            if let prev = history.undo(current: doc) { doc = prev }
        }
        #expect(history.redoStack.count <= 5)
        for _ in 0..<5 {
            if let next = history.redo(current: doc) { doc = next }
        }
        #expect(history.undoStack.count <= 5)
    }
}
