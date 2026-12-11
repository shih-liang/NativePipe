import AppKit
import NativePipeProtocol
import NativePipeSharing
import XCTest
@testable import NativePipeWindowing

@MainActor
private final class DragRecordingView: NSView {
    var draggedItems: [NSDraggingItem] = []
    override func beginDraggingSession(with items: [NSDraggingItem], event: NSEvent, source: any NSDraggingSource) -> NSDraggingSession {
        draggedItems = items
        return NSDraggingSession()
    }
}

@MainActor
private final class DragRangeFiles: UserFileAccess {
    var exports = 0
    func importFiles(_ urls: [URL], progress: @escaping @Sendable (FileTransferProgress) -> Void) async throws -> [URL] { urls }
    func exportFile(_ remote: URL, to local: URL) async throws {
        exports += 1
    }
}

@MainActor
final class FileDragBridgeTests: XCTestCase {
    private func event() throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDragged, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
    }
    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw POSIXError(.ETIMEDOUT)
    }
    private func offer(_ drag: FileDragBridge, token: UInt32 = 1) throws {
        drag.receive(.init(.offered, token: token))
        drag.receive(.init(.sourceData, token: token,
            data: FileTransferURLs.encode([try RemoteFileURL.make("/guest/folder.txt")])))
    }

    func testBoundaryCrossingBeforeGuestOfferStartsDragWithoutFurtherMouseMotion() async throws {
        _ = NSApplication.shared
        let bridge = WindowBridge(frameSource: nil)
        bridge.sharing = SharingSession(transport: DragRangeFiles())
        let drag = FileDragBridge(bridge: bridge, isLiveDrag: { _ in true })
        defer { drag.disconnect(); bridge.clipboard.stop() }

        let view = DragRecordingView()
        XCTAssertFalse(drag.beginExportIfNeeded(view: view, event: try event()))
        try offer(drag)
        try await until { !view.draggedItems.isEmpty }
        XCTAssertTrue(view.draggedItems.first?.item is NSFilePromiseProvider)
    }

    func testDirectoryURIWithoutSlashWaitsForMetadataThenDragsResolvedURL() async throws {
        _ = NSApplication.shared
        let bridge = WindowBridge(frameSource: nil), files = DragRangeFiles()
        bridge.sharing = SharingSession(transport: files)
        let drag = FileDragBridge(bridge: bridge, reportError: { _ in XCTFail("Expected successful publication") })
        defer { drag.disconnect(); bridge.clipboard.stop() }
        var release: CheckedContinuation<[URL], Never>?
        bridge.sharing?.hostVolume = ClosureHostVolume { urls, _, purpose in
            XCTAssertEqual(urls.map(\.path), ["/guest/folder.txt"])
            XCTAssertFalse(urls[0].hasDirectoryPath); XCTAssertEqual(purpose, .drag)
            return await withCheckedContinuation { release = $0 }
        }
        try offer(drag)
        try await until { release != nil }
        let view = DragRecordingView()
        XCTAssertFalse(drag.beginExportIfNeeded(view: view, event: try event()))
        XCTAssertTrue(view.draggedItems.isEmpty)
        let mountedFolder = URL(fileURLWithPath: "/Volumes/Test Shared/folder.txt", isDirectory: true)
        try XCTUnwrap(release).resume(returning: [mountedFolder])
        // This test has no physically pressed button: a delayed callback must
        // never start a surprise drag. Start a new source gesture whose mount
        // is ready and inspect its writers without posting any OS input.
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(view.draggedItems.isEmpty)
        bridge.sharing?.hostVolume = ClosureHostVolume { _, _, _ in [mountedFolder] }
        try offer(drag, token: 2)
        // A HiDPI preview can arrive before its drag-icon role. Its viewport
        // still sets the size of the Mac icon even before its texture is ready.
        bridge.apply(.surfaceCreated(surface: 97))
        bridge.apply(.committed(surface: 97, frame: .init(
            resourceID: 1, width: 128, height: 128, bytesPerRow: 512,
            format: .bgra8888, scale: 2, viewportDestination: .init(width: 24, height: 28))))
        bridge.apply(.dragIconChanged(surface: 97))
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertTrue(drag.beginExportIfNeeded(view: view, event: try event()))
        let item = try XCTUnwrap(view.draggedItems.first)
        XCTAssertEqual(item.draggingFrame.size, CGSize(width: 24, height: 24))
        let writer = try XCTUnwrap(item.item as? NSURL)
        XCTAssertEqual(writer as URL, mountedFolder); XCTAssertTrue((writer as URL).hasDirectoryPath)
        XCTAssertFalse(view.draggedItems.first?.item is NSFilePromiseProvider)
        XCTAssertEqual(files.exports, 0)
    }

    func testMouseUpWhileMountWaitsDiscardsLatePublication() async throws {
        let bridge = WindowBridge(frameSource: nil), files = DragRangeFiles()
        bridge.sharing = SharingSession(transport: files)
        var failures = 0, release: CheckedContinuation<[URL], Never>?
        let drag = FileDragBridge(bridge: bridge, reportError: { _ in failures += 1 })
        defer { drag.disconnect(); bridge.clipboard.stop() }
        bridge.sharing?.hostVolume = ClosureHostVolume { _, _, _ in await withCheckedContinuation { release = $0 } }
        try offer(drag); try await until { release != nil }
        let view = DragRecordingView()
        XCTAssertFalse(drag.beginExportIfNeeded(view: view, event: try event()))
        drag.pointerReleased()
        try XCTUnwrap(release).resume(returning: [URL(fileURLWithPath: "/Volumes/Test Shared/folder", isDirectory: true)])
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(drag.beginExportIfNeeded(view: view, event: try event()))
        XCTAssertTrue(view.draggedItems.isEmpty); XCTAssertEqual(files.exports, 0); XCTAssertEqual(failures, 0)
    }

    func testDisconnectWhileMountWaitsCannotStartLaterDrag() async throws {
        let bridge = WindowBridge(frameSource: nil), files = DragRangeFiles()
        bridge.sharing = SharingSession(transport: files)
        var failures = 0, release: CheckedContinuation<[URL], Never>?
        let drag = FileDragBridge(bridge: bridge, reportError: { _ in failures += 1 })
        defer { drag.disconnect(); bridge.clipboard.stop() }
        bridge.sharing?.hostVolume = ClosureHostVolume { _, _, _ in await withCheckedContinuation { release = $0 } }
        try offer(drag); try await until { release != nil }
        let view = DragRecordingView()
        XCTAssertFalse(drag.beginExportIfNeeded(view: view, event: try event()))
        drag.disconnect()
        try XCTUnwrap(release).resume(returning: [URL(fileURLWithPath: "/Volumes/Test Shared/folder", isDirectory: true)])
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(drag.beginExportIfNeeded(view: view, event: try event()))
        XCTAssertTrue(view.draggedItems.isEmpty); XCTAssertEqual(files.exports, 0); XCTAssertEqual(failures, 0)
    }

    func testUnavailableVolumeDragsPromisesThatCopyOverFileConnection() async throws {
        _ = NSApplication.shared
        for unavailable in [true, false] {
            let bridge = WindowBridge(frameSource: nil), files = DragRangeFiles()
            bridge.sharing = SharingSession(transport: files)
            var failures = 0
            let drag = FileDragBridge(bridge: bridge, reportError: { _ in failures += 1 })
            defer { drag.disconnect(); bridge.clipboard.stop() }
            // An unmountable volume, or none at all: both copy on drop.
            if unavailable { bridge.sharing?.hostVolume = unavailableVolume() }
            try offer(drag)
            // Let publication fail first: a pending gesture resumed without a
            // pressed button would be discarded instead.
            try await Task.sleep(for: .milliseconds(20))
            let view = DragRecordingView()
            XCTAssertTrue(drag.beginExportIfNeeded(view: view, event: try event()))
            let item = try XCTUnwrap(view.draggedItems.first)
            XCTAssertEqual(item.draggingFrame.size, CGSize(width: 32, height: 32))
            let promise = try XCTUnwrap(item.item as? NSFilePromiseProvider)
            XCTAssertEqual(promise.delegate?.filePromiseProvider(promise, fileNameForType: promise.fileType), "folder.txt")
            // Nothing is copied until the destination asks for the promise.
            XCTAssertEqual(files.exports, 0); XCTAssertEqual(failures, 0)
        }
    }

    func testLinuxTextDragBecomesOneMacItemWithEveryRepresentation() async throws {
        _ = NSApplication.shared
        let bridge = WindowBridge(frameSource: nil)
        bridge.sharing = SharingSession(transport: DragRangeFiles())
        var sent: [FileDragMessage] = []
        bridge.output = { if case .fileDrag(let message) = $0 { sent.append(message) } }
        let drag = FileDragBridge(bridge: bridge, reportError: { XCTFail("Unexpected failure: \($0)") })
        defer { drag.disconnect(); bridge.clipboard.stop() }
        drag.receive(.init(.offered, token: 9, data: FileDragMessage.typeList(["text/plain", "text/html", "image/x-unknown"])))
        let reads = sent.filter { $0.action == .readSource }.map { FileDragMessage.type(in: $0.data) }
        XCTAssertEqual(reads, ["text/html", "text/plain"], "Rich text is read with its plain-text companion")
        drag.receive(.init(.sourceData, token: 9, data: FileDragMessage.tagged("text/html", Data("<b>Hi</b>".utf8))))
        drag.receive(.init(.sourceData, token: 9, data: FileDragMessage.tagged("text/plain", Data("Hi".utf8))))
        let view = DragRecordingView()
        XCTAssertTrue(drag.beginExportIfNeeded(view: view, event: try event()))
        let item = try XCTUnwrap(view.draggedItems.first?.item as? NSPasteboardItem)
        XCTAssertEqual(item.string(forType: .html), "<b>Hi</b>")
        XCTAssertEqual(item.string(forType: .string), "Hi")
        XCTAssertEqual(sent.last.map { FileDragMessage.type(in: $0.data) }, "text/html")
        XCTAssertEqual(sent.last?.action, .exportBegan)
    }

    func testDragTypeTagsStayCompatibleWithOlderPeers() {
        XCTAssertEqual(FileDragMessage.types(in: nil), ["text/uri-list"])
        XCTAssertEqual(FileDragMessage.type(in: nil), "text/uri-list")
        let plain = Data("file:///tmp/a\r\n".utf8)
        XCTAssertEqual(FileDragMessage.untag(plain).type, "text/uri-list")
        XCTAssertEqual(FileDragMessage.untag(plain).bytes, plain)
        let tagged = FileDragMessage.untag(FileDragMessage.tagged("text/plain", Data("x".utf8)))
        XCTAssertEqual(tagged.type, "text/plain"); XCTAssertEqual(tagged.bytes, Data("x".utf8))
    }
}
