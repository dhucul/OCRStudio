import XCTest
import CoreGraphics
import PDFKit
import ImageIO
import UniformTypeIdentifiers
@testable import OCRStudio

@MainActor
final class AuditRegressionTests: XCTestCase {
    private func bitmap(mark: Bool) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 600, height: 600, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 600, height: 600))
        if mark {
            ctx.setFillColor(gray: 0.5, alpha: 1)
            ctx.fill(CGRect(x: 60, y: 80, width: 5, height: 5))
        }
        return try XCTUnwrap(ctx.makeImage())
    }

    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testSmallMarkSurvivesBlankDetection() async throws {
        let img = SendableImage(cgImage: try bitmap(mark: true))
        let result = OCRPageResult(lines: [], barcodes: [], imageWidth: 600, imageHeight: 600)
        let page = ProcessedPage(image: img, original: img, dpi: 72, ocr: result, sourceName: "mark")
        let blank = await JobManager().isBlankPage(page)
        print("5 x 5 gray mark on 600 x 600 white page, classified blank =", blank)
        XCTAssertFalse(blank)
    }

    func testFlatbedBlankIsImported() async throws {
        let path = try folder().appendingPathComponent("flatbed.tif")
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(path as CFURL, UTType.tiff.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, try bitmap(mark: false), nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let model = AppModel()
        var settings = Settings()
        settings.enhanceContrast = false
        settings.denoise = false
        settings.detectBarcodes = false
        model.finishScan(captured: [path], error: nil, settings: settings)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(60))
        while model.isBusy && clock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        print("Flatbed completion:", model.status)
        XCTAssertFalse(model.isBusy)
        XCTAssertEqual(model.pages.count, 1)
    }

    func testSettingsRecoverPerField() throws {
        let data = Data(#"{"recognitionLanguages":["fr-FR"],"rasterDPI":"bad","textLayerPolicy":"legacy","grayscale":null}"#.utf8)
        let result = try JSONDecoder().decode(Settings.self, from: data)
        XCTAssertEqual(result.recognitionLanguages, ["fr-FR"])
        XCTAssertFalse(result.grayscale)
        XCTAssertEqual(result.rasterDPI, 200)
    }

    func testPersistedInvalidDPIRecovers() throws {
        let result = try JSONDecoder().decode(Settings.self, from: Data(#"{"rasterDPI":0}"#.utf8))
        XCTAssertEqual(result.rasterDPI, 200)
    }

    func testWatcherImportsOrdinarySuffixAndSkipsItsOutput() async throws {
        let dir = try folder()
        let watcher = WatchFolderService()
        var received: [String] = []
        await watcher.setHandler { url in received.append(url.lastPathComponent); return true }
        try await watcher.start(folder: dir, pollInterval: 0.02)
        let source = dir.appendingPathComponent("receipt-ocr.pdf")
        try Data().write(to: source)
        try Data().write(to: JobManager.outputURL(for: source, directory: dir))
        try await Task.sleep(for: .milliseconds(500))
        await watcher.stop()
        print("Names received:", received)
        XCTAssertEqual(received, ["receipt-ocr.pdf"])
    }

    func testSubnanosecondInterval() async throws {
        let dir = try folder()
        let watcher = WatchFolderService()
        do {
            try await watcher.start(folder: dir, pollInterval: 0.1e-9)
            await watcher.stop()
            XCTFail("Accepted an interval that rounds down to a zero-duration sleep")
        } catch { XCTAssertTrue(error is CocoaError) }
    }

    func testGeneratedNameFitsByteLimitedVolume() throws {
        let dir = try folder()
        let name = String(repeating: "👩‍🔬", count: 20) + ".tif"
        let source = dir.appendingPathComponent(name)
        let output = JobManager.outputURL(for: source, directory: dir)
        print("Input and output UTF-8 lengths:", name.utf8.count, output.lastPathComponent.utf8.count)
        XCTAssertLessThanOrEqual(output.lastPathComponent.utf8.count, 255)
    }
}
