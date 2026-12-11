import Foundation
import Testing
@testable import SimpleVector
@testable import SimpleVectorCore
@testable import SimpleVectorMCPCore

@Suite("SimpleVectorApp & MCP Tests")
struct SimpleVectorAppTests {

    @Test("AppModel & VectorController editing, Open Recent, and MCP server tools")
    @MainActor
    func testControllerAndMCP() throws {
        let model = AppModel(startServices: false, persistEnabled: false)
        let ctrl = model.controller
        #expect(ctrl.document.pages.count == 1)
        #expect(ctrl.document.totalElementsCount == 0)

        let initialCount = ctrl.currentPage.elements.count
        ctrl.stampActiveSignature()
        #expect(ctrl.currentPage.elements.count == initialCount + 1)

        ctrl.undo()
        #expect(ctrl.currentPage.elements.count == initialCount)

        // Verify Open Recent list recording and clearing
        let dummyURL = URL(fileURLWithPath: "/tmp/test-simplevector.pdf")
        model.recordRecentURL(dummyURL)
        #expect(model.recentURLs.first?.standardizedFileURL == dummyURL.standardizedFileURL)
        model.clearRecentURLs()
        #expect(model.recentURLs.isEmpty)

        // Verify MCP Server tool listing, JSON-RPC error codes, and URL-encoded snapshot query
        var lastPath = ""
        let mcp = SimpleVectorMCPServer(transport: { _, path, _ in
            lastPath = path
            return APIResponse(status: 200, data: Data("{\"ok\":true}".utf8), contentType: "application/json")
        })
        let initResp = mcp.handle(line: "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\"}") ?? ""
        #expect(initResp.contains("\"version\":\"0.2.5\""))
        let listResp = mcp.handle(line: "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}") ?? ""
        #expect(listResp.contains("simplevector_sign"))
        #expect(listResp.contains("simplevector_edit_text"))
        let parseErr = mcp.handle(line: "{not-json") ?? ""
        #expect(parseErr.contains("-32700"))
        let unknownMethod = mcp.handle(line: "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"nope\"}") ?? ""
        #expect(unknownMethod.contains("-32601"))
        let unknownTool = mcp.handle(line: "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"missing_tool\"}}") ?? ""
        #expect(unknownTool.contains("-32602"))
        _ = mcp.handle(line: "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"simplevector_snapshot\",\"arguments\":{\"view\":\"compact view\"}}}")
        #expect(lastPath == "/v1/snapshot.png?view=compact%20view")
    }

    @Test("saveFile updates document title and English localization has no French leaks")
    @MainActor
    func testSaveFileUpdatesTitleAndEnglishLocalization() throws {
        let model = AppModel(startServices: false, persistEnabled: false)
        let ctrl = model.controller
        ctrl.document.title = "OldTitle"

        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SimpleVectorRenamed_\(UUID().uuidString).svg")
        defer { try? FileManager.default.removeItem(at: outURL) }

        try ctrl.saveFile(to: outURL)
        #expect(ctrl.document.title == outURL.deletingPathExtension().lastPathComponent)

        let previousLang = Localization.current
        defer { Localization.current = previousLang }
        Localization.current = .en

        let textEl = VectorElement(name: "T", kind: .text(TextPayload(text: "Hello")), frame: VectorRect(x: 0, y: 0, width: 50, height: 14))
        let stampEl = VectorElement(name: "S", kind: .stamp(StampPayload(stampKind: .approved, title: "OK")), frame: VectorRect(x: 0, y: 0, width: 50, height: 30))
        #expect(textEl.typeBadge == "TEXT")
        #expect(stampEl.typeBadge == "STAMP")
        #expect(PageFormatPreset.a4Landscape.shortLabel == "A4 Landscape")
        #expect(PageFormatPreset.stage16x9.shortLabel == "16:9 Stage")
        #expect(Format.percent(1.0) == "100%")
        #expect(Format.points(1.5) == "1.5 pt")

        Localization.current = .fr
        #expect(Format.percent(1.0) == "100 %")
        #expect(Format.points(1.5) == "1,5 pt")

        Localization.current = .en
        var dupDoc = VectorDocument(title: "Doc", pages: [VectorPage(title: "Page 1")])
        _ = VectorOperations.duplicatePage(in: &dupDoc, at: 0)
        #expect(dupDoc.pages[1].title.contains("(copy)"))

        // Verify HTTP POST /v1/text expands text frame width via updateTextFrameForEditedContent
        var pdfTextPayload = TextPayload(text: "Court", fontFamily: "Helvetica Neue", fontSize: 12.0, isPDFExtracted: true)
        pdfTextPayload.originalPDFText = "Court"
        pdfTextPayload.originalPDFRect = VectorRect(x: 50, y: 80, width: 42, height: 14)
        let pdfTextEl = VectorElement(
            name: "Court",
            kind: .text(pdfTextPayload),
            frame: VectorRect(x: 50, y: 80, width: 42, height: 14)
        )
        ctrl.document = VectorDocument(title: "HTTPText", pages: [VectorPage(title: "P1", elements: [pdfTextEl])])
        ctrl.currentPageIndex = 0
        let resp = ctrl.handleHTTPRequestForTesting(
            method: "POST",
            path: "/v1/text",
            args: ["page": 1, "match": "Court", "text": "Texte beaucoup plus long remplaçant l'original"]
        )
        #expect(resp.status == 200)
        let updatedEl = try #require(ctrl.document.pages[0].elements.first)
        #expect(updatedEl.frame.width > 120.0)
    }

    @Test("Canvas hitTestElement respects element rotation and deleteSelectedElements skips locked-only selection")
    @MainActor
    func testRotatedHitTestAndLockedDeleteAndBuildDateLabel() throws {
        // Horizontal bar 200x20 centered at (200, 200), rotated 90 degrees -> now spans x: 190..210, y: 100..300
        let bar = VectorElement(
            name: "RotatedBar",
            kind: .shape(ShapePayload(shapeType: .rectangle)),
            frame: VectorRect(x: 100, y: 190, width: 200, height: 20),
            rotationDegrees: 90.0
        )

        // Point (200, 120) lies inside the rotated vertical bar, NOT inside its unrotated frame (y: 190..210)
        let hitInsideRotated = CanvasViewportView.hitTestElement(
            at: VectorPoint(x: 200, y: 120),
            in: [bar],
            textOnly: false
        )
        #expect(hitInsideRotated?.id == bar.id)

        // Point (120, 200) lies inside the unrotated frame, NOT inside the 90°-rotated vertical bar
        let hitOutsideRotated = CanvasViewportView.hitTestElement(
            at: VectorPoint(x: 120, y: 200),
            in: [bar],
            textOnly: false
        )
        #expect(hitOutsideRotated == nil)

        // Deleting a locked-only selection must not push a no-op undo snapshot
        let model = AppModel(startServices: false, persistEnabled: false)
        let ctrl = model.controller
        var lockedEl = bar
        lockedEl.locked = true
        ctrl.document.pages[0].elements = [lockedEl]
        ctrl.history.clear()
        ctrl.selection = [lockedEl.id]
        ctrl.deleteSelectedElements()
        #expect(ctrl.currentPage.elements.count == 1)
        #expect(!ctrl.history.canUndo)

        // AppVersion.buildDateLabel with nil build must not emit dangling "Build · "
        let ver = AppVersion(version: "0.2.5", build: nil, buildDate: "2026-12-11 14:30")
        #expect(ver.buildDateLabel == "2026-12-11 14:30")
    }
}
