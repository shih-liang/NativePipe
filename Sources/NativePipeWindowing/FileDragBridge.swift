import AppKit
import NativePipeProtocol
import NativePipeSharing
import OSLog

/// One AppKit/Wayland drag state machine for VMHost and RemoteHost.
/// Intra-Linux drags keep their original Wayland path until the pointer exits
/// our windows; only then does AppKit take over the external drag.
/// Files travel through the machine's SharingSession: Linux files leave as URLs
/// on the shared volume or, without one, as file promises copied when dropped.
/// Text, links, HTML and images are converted by ContentFormats in both
/// directions; a file drag offers files only.
@MainActor
final class FileDragBridge: NSObject, NSDraggingSource {
    private static let log = Logger(subsystem: "com.nativepipe", category: "FileDrag")
    weak var bridge: WindowBridge?
    private var nextToken: UInt32 = 0
    private var incoming: UInt32 = 0
    private var accepted = false
    private var target: UInt32 = 0
    private var incomingSequence = -1
    private var incomingURLs: [URL] = []
    /// What the current Mac drag offers Linux, and where its data lives.
    private var incomingFiles = false
    private var incomingTypes: [String] = []
    private var incomingPasteboard: NSPasteboard?
    private var importedURLs: [URL]?
    private var transfers: [UInt32: Task<Void, Never>] = [:]
    private var droppedImports: Set<UInt32> = []
    private var generation: UInt64 = 0
    private var outgoing: UInt32 = 0
    private var outgoingURLs: [URL] = []
    private var outgoingHostURLs: [URL]?
    /// A Linux drag of content rather than files: the types read, their bytes,
    /// and the pasteboard item made from them.
    private var outgoingWanted: [String] = []
    private var outgoingContent: [String: Data] = [:]
    private var outgoingItem: NSPasteboardItem?
    /// The shared volume is unavailable for this drag: export copies instead.
    private var copyingOut = false
    private var promises: [LinuxFilePromise] = []
    private var remaining = 0
    private var failed = false
    private var publication: Task<Void, Never>?
    private weak var pendingExportView: NSView?
    private var pendingExportEvent: NSEvent?
    private let reportError: (Error) -> Void
    private let isLiveDrag: (NSView) -> Bool
    private var session: NSDraggingSession?
    private var dropped = false
    private var localDrop = false

    init(bridge: WindowBridge, reportError: ((Error) -> Void)? = nil,
         isLiveDrag: @escaping (NSView) -> Bool = { view in
             NSEvent.pressedMouseButtons & 1 != 0 && view.window != nil
         }) {
        self.bridge = bridge
        self.reportError = reportError ?? { [weak bridge] error in bridge?.reportFileTransferError(error) }
        self.isLiveDrag = isLiveDrag
    }

    func receive(_ message: FileDragMessage) {
        switch message.action {
        case .offered:
            Self.log.debug("Guest offered drag \(message.token)")
            guard session == nil, !dropped, bridge?.sharing != nil else { return }
            // A drag can cross the boundary before Linux sends the offer.
            if outgoing != 0 { clearExport() }
            outgoing = message.token; outgoingURLs = []
            let types = FileDragMessage.types(in: message.data)
            outgoingWanted = types.contains(FileDragMessage.fileList)
                ? [FileDragMessage.fileList] : ContentFormats.preferredGuestTypes(from: types)
            for type in outgoingWanted { send(.init(.readSource, token: outgoing, data: Data(type.utf8))) }
        case .sourceData:
            guard message.token == outgoing, let data = message.data else { return }
            let (type, bytes) = FileDragMessage.untag(data)
            guard type == FileDragMessage.fileList, let files = try? FileTransferURLs.decode(bytes), !files.isEmpty else {
                // Content, including web links in a URI list.
                outgoingContent[type] = bytes
                guard outgoingWanted.allSatisfy({ outgoingContent[$0] != nil }) else { return }
                let item = NSPasteboardItem()
                var written = false
                for wanted in outgoingWanted {
                    if let content = outgoingContent[wanted] { written = ContentFormats.write(content, mime: wanted, to: item) || written }
                }
                outgoingItem = written ? item : nil
                resumePendingExport()
                return
            }
            outgoingURLs = files
            publication?.cancel(); outgoingHostURLs = nil; copyingOut = false
            if let sharing = bridge?.sharing, !outgoingURLs.isEmpty {
                let token = outgoing, connection = generation, files = outgoingURLs
                publication = Task { @MainActor [weak self] in
                    do {
                        // Preparing names while Linux owns the gesture avoids
                        // waiting for a whole-file transfer at the Mac boundary.
                        let shared = try await sharing.hostFiles(for: files, purpose: .drag)
                        try Task.checkCancellation()
                        guard let self, self.generation == connection, self.outgoing == token else { return }
                        switch shared {
                        case .mounted(let urls): self.outgoingHostURLs = urls
                        case .deferred:
                            Self.log.info("Drag \(token) copies files when dropped")
                            self.copyingOut = true
                        }
                        self.resumePendingExport()
                    } catch {
                        guard !(error is CancellationError), let self,
                              self.generation == connection, self.outgoing == token else { return }
                        self.clearExport()
                        self.reportError(error)
                    }
                }
            }
            Self.log.debug("Drag \(message.token) offers \(self.outgoingURLs.count) files")
        case .accepted:
            if message.token == incoming { accepted = message.data == Data([1]) }
        case .finished:
            transfers[message.token]?.cancel()
            transfers[message.token] = nil
            droppedImports.remove(message.token)
            if message.token == incoming, localDrop {
                send(.init(.exportEnded, token: outgoing, data: message.data ?? Data([0])))
                clearExport()
            }
        case .requestData:
            if message.token == incoming { supplyIncoming(type: FileDragMessage.type(in: message.data)) }
        default: break
        }
    }

    func destination(_ info: NSDraggingInfo, window: UInt32, point: CGPoint, entering: Bool) -> NSDragOperation {
        guard bridge?.sharing != nil, info.draggingSourceOperationMask.contains(.copy) else { return [] }
        let pasteboard = info.draggingPasteboard
        let own = (info.draggingSource as AnyObject?) === self && !outgoingURLs.isEmpty
        // A file drag offers files only: text forms of their names would make
        // some Linux apps insert the path instead of the file.
        let files = own || pasteboard.canReadObject(forClasses: [NSURL.self, NSFilePromiseReceiver.self],
            options: [.urlReadingFileURLsOnly: true])
        let types = files ? [FileDragMessage.fileList] : ContentFormats.mimeTypes(for: pasteboard)
        guard !types.isEmpty else { return [] }
        if incomingSequence != info.draggingSequenceNumber {
            if !droppedImports.contains(incoming) {
                transfers[incoming]?.cancel(); transfers[incoming] = nil
            }
            repeat { nextToken &+= 1 } while nextToken == 0
            incoming = nextToken; incomingSequence = info.draggingSequenceNumber
            importedURLs = nil
            incomingFiles = files; incomingTypes = types; incomingPasteboard = pasteboard
            incomingURLs = own ? outgoingURLs : !files ? [] : (pasteboard.readObjects(forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
            if own { importedURLs = outgoingURLs }
        }
        if entering || target != window {
            target = window; accepted = false
            send(.init(.enter, token: incoming, window: window, x: point.x, y: point.y,
                       data: FileDragMessage.typeList(incomingTypes)))
            return .copy // Negotiation completes asynchronously at the next update.
        }
        send(.init(.motion, token: incoming, window: window, x: point.x, y: point.y))
        return accepted ? .copy : []
    }

    func leave() {
        if incoming != 0 { send(.init(.leave, token: incoming)) }
        target = 0; accepted = false
    }

    func perform(_ info: NSDraggingInfo) -> Bool {
        guard accepted, let sharing = bridge?.sharing else { return false }
        let token = incoming
        // Content is read by Linux on demand, type by type (requestData).
        if !incomingFiles { send(.init(.drop, token: token)); return true }
        let own = (info.draggingSource as AnyObject?) === self
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let receivers = info.draggingPasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
        guard own || !urls.isEmpty || !receivers.isEmpty else { return false }
        send(.init(.drop, token: token))
        droppedImports.insert(token)
        if own {
            localDrop = true
            send(.init(.exportDropped, token: outgoing))
            send(.init(.payload, token: token, data: FileTransferURLs.encode(outgoingURLs)))
            return true
        }
        if receivers.isEmpty, !urls.isEmpty { supplyIncomingFiles(); return true }
        let receipt: IncomingDragFiles
        do { receipt = try IncomingDragFiles(info.draggingPasteboard) }
        catch {
            send(.init(.payload, token: token))
            reportError(error)
            return true
        }
        let connection = generation
        transfers[token] = Task { [weak self] in
            defer { withExtendedLifetime(receipt) {} }
            do {
                let imported = try await receipt.importFiles(using: sharing)
                guard let self, self.generation == connection else { return }
                self.transfers[token] = nil
                self.send(.init(.payload, token: token, data: FileTransferURLs.encode(imported)))
            } catch {
                guard let self, self.generation == connection else { return }
                self.transfers[token] = nil
                self.send(.init(.payload, token: token))
                if !(error is CancellationError) { self.reportError(error) }
            }
        }
        return true
    }

    /// Linux asked for one type of the Mac drag.
    private func supplyIncoming(type: String) {
        guard !incomingFiles else {
            if type == FileDragMessage.fileList { supplyIncomingFiles() }
            else { send(.init(.payload, token: incoming, data: FileDragMessage.tagged(type, Data()))) }
            return
        }
        var bytes = incomingPasteboard.flatMap { ContentFormats.data(forMIME: type, from: $0) } ?? Data()
        if bytes.count > WindowWire.maximumClipboardDataSize { bytes = Data() }
        send(.init(.payload, token: incoming, data: FileDragMessage.tagged(type, bytes)))
    }

    private func supplyIncomingFiles() {
        let token = incoming
        if let importedURLs {
            send(.init(.payload, token: token, data: FileTransferURLs.encode(importedURLs)))
            return
        }
        guard transfers[token] == nil, !incomingURLs.isEmpty, let sharing = bridge?.sharing else { return }
        let urls = incomingURLs
        let connection = generation
        transfers[token] = Task { [weak self] in
            do {
                let imported = try await sharing.guestURLs(for: urls, purpose: .drag)
                guard let self, self.generation == connection else { return }
                self.transfers[token] = nil
                if self.incoming == token { self.importedURLs = imported }
                self.send(.init(.payload, token: token, data: FileTransferURLs.encode(imported)))
            } catch {
                guard let self, self.generation == connection else { return }
                self.transfers[token] = nil
                self.send(.init(.payload, token: token))
                if !(error is CancellationError) { self.reportError(error) }
            }
        }
    }

    /// A delayed mount may finish after mouse-up or after the source view
    /// disappears. Start only the same live gesture.
    private func resumePendingExport() {
        guard let view = pendingExportView, let event = pendingExportEvent else { return }
        pendingExportView = nil; pendingExportEvent = nil
        guard isLiveDrag(view) else { clearExport(); return }
        _ = beginExportIfNeeded(view: view, event: event)
    }

    func beginExportIfNeeded(view: NSView, event: NSEvent) -> Bool {
        guard session == nil, !dropped, let bridge, let sharing = bridge.sharing else { return false }
        if bridge.containsGuestWindow(at: NSEvent.mouseLocation) {
            pendingExportView = nil; pendingExportEvent = nil
            return false
        }
        guard outgoing != 0, !outgoingURLs.isEmpty || outgoingItem != nil else {
            pendingExportView = view; pendingExportEvent = event
            return false
        }
        let icons: [NSImage], writers: [any NSPasteboardWriting]
        func fileIcons(_ urls: [URL]) -> [NSImage] {
            urls.map { NSWorkspace.shared.icon(for: $0.hasDirectoryPath ? .folder : .data) }
        }
        if outgoingURLs.isEmpty, let item = outgoingItem {
            icons = [NSWorkspace.shared.icon(for: .text)]; writers = [item]
        } else if let hostURLs = outgoingHostURLs {
            icons = fileIcons(hostURLs); writers = hostURLs.map { $0 as NSURL }
        } else if copyingOut {
            let token = outgoing
            promises = outgoingURLs.map { remote in
                LinuxFilePromise(remote: remote, sharing: sharing)
            }
            remaining = promises.count; failed = false
            for promise in promises {
                promise.completed = { [weak self] error in
                    guard let self, self.outgoing == token else { return }
                    if let error, !(error is CancellationError) { self.failed = true; self.reportError(error) }
                    self.remaining -= 1
                    self.finishExportIfReady()
                }
            }
            icons = fileIcons(outgoingURLs); writers = promises.map(\.provider)
        } else {
            // The source URI may omit directory metadata. AppKit rejects the
            // generic UTType.item, so never guess .data or block its event
            // loop: wait for publication to return mounted URLs or fail.
            pendingExportView = view; pendingExportEvent = event
            return false
        }
        pendingExportView = nil; pendingExportEvent = nil
        dropped = false; localDrop = false
        let point = view.convert(event.locationInWindow, from: nil)
        var iconSide: CGFloat = 48
        if !outgoingURLs.isEmpty {
            iconSide = 32
            if let size = bridge.dragIconPointSize, size.width > 0, size.height > 0 {
                // The host uses a square file icon even when the Linux preview
                // is rectangular. Fit it inside the preview's logical bounds.
                iconSide = min(size.width, size.height, 48)
            }
        }
        let items = writers.enumerated().map { i, writer in
            let item = NSDraggingItem(pasteboardWriter: writer)
            let image = icons[i]
            item.setDraggingFrame(NSRect(x: point.x + CGFloat(i * 4), y: point.y,
                width: iconSide, height: iconSide), contents: image)
            return item
        }
        // Tells the Linux source which type the Mac is taking.
        let taken = outgoingURLs.isEmpty ? outgoingWanted.first ?? FileDragMessage.fileList : FileDragMessage.fileList
        send(.init(.exportBegan, token: outgoing, data: Data(taken.utf8)))
        Self.log.debug("AppKit begins drag \(self.outgoing)")
        bridge.hideDragIcon()
        session = view.beginDraggingSession(with: items, event: event, source: self)
        return true
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        Self.log.debug("AppKit ended drag \(self.outgoing), operation \(operation.rawValue)")
        self.session = nil
        guard outgoing != 0 else { return }
        if operation.contains(.copy) {
            dropped = true
            send(.init(.exportDropped, token: outgoing))
            if !localDrop { finishExportIfReady() }
        } else {
            send(.init(.exportEnded, token: outgoing, data: Data([0])))
            clearExport()
        }
    }
    private func finishExportIfReady() {
        guard dropped, remaining == 0 else { return }
        Self.log.debug("Drag \(self.outgoing) finished, failed \(self.failed)")
        send(.init(.exportEnded, token: outgoing, data: Data([failed ? 0 : 1])))
        clearExport()
    }
    private func clearExport() {
        publication?.cancel(); publication = nil
        pendingExportView = nil; pendingExportEvent = nil
        outgoing = 0; outgoingURLs = []; outgoingHostURLs = nil
        outgoingWanted = []; outgoingContent = [:]; outgoingItem = nil
        // AppKit's providers own their promises; writes already asked for finish.
        copyingOut = false; promises = []; remaining = 0; failed = false
        dropped = false; localDrop = false
    }
    func pointerReleased() { if session == nil && !dropped { clearExport() } }
    private func send(_ message: FileDragMessage) { bridge?.send(.fileDrag(message)) }
    func disconnect() {
        generation &+= 1
        for task in transfers.values { task.cancel() }
        transfers.removeAll(); droppedImports.removeAll()
        incoming = 0; incomingSequence = -1; target = 0; accepted = false
        importedURLs = nil; incomingURLs = []
        incomingFiles = false; incomingTypes = []; incomingPasteboard = nil
        clearExport()
    }
}
