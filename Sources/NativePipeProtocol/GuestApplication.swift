import Foundation

/// Metadata from the ordinary-user compositor. Only the desktop ID is sent
/// back when launching: macOS never parses or executes a cached Exec command.
public struct GuestApplication: Identifiable, Codable, Sendable, Equatable {
    public let id, name, executable: String
    public let comment, startupWMClass, iconName: String?
    /// PNG thumbnail or original SVG bytes, rendered by AppKit on the Mac.
    public var iconData: Data?
    /// The MIME types it opens (its desktop entry's MimeType). Optional so
    /// catalogs saved before this field still decode.
    public let mimeTypes: [String]?

    public init(id: String, name: String, comment: String? = nil, executable: String = "",
                startupWMClass: String? = nil, iconName: String? = nil, iconData: Data? = nil,
                mimeTypes: [String]? = nil) {
        self.id = id; self.name = name; self.comment = comment; self.executable = executable
        self.startupWMClass = startupWMClass; self.iconName = iconName; self.iconData = iconData
        self.mimeTypes = mimeTypes
    }
    public func matches(applicationID: String) -> Bool {
        WindowApplicationIdentity.matches(applicationID, candidates: [
            id, URL(fileURLWithPath: executable).lastPathComponent, startupWMClass
        ])
    }
    public var fallbackSystemImageName: String {
        iconName == "utilities-terminal" ? "terminal.fill" : "app.fill"
    }
}

/// `open` launches an application with files: "app-id\nfile:///…" (one URI per line).
public enum ApplicationAction: UInt32, Sendable { case list, launch, icon, appearance, open }

/// Wire formats understood by the Mac's native image decoder.
public enum ApplicationIconFormat: UInt32, Sendable { case png = 1, svg = 2 }

/// NPAP replies inside the existing NPIP event stream. Catalogs are streamed
/// in batches of up to 32 metadata records, followed by an explicit completion.
/// Icons are separately requested PNG thumbnails or original SVG files.
public enum ApplicationReply: Sendable {
    case batch(UInt32, [GuestApplication])
    case launched(UInt32, Int32, String)
    case changed
    case end(UInt32, String)
    case icon(UInt32, ApplicationIconFormat, Data)
    case exited(Int32, Int32)
    /// Token, error message (empty on success) and the worker's JSON document.
    case accessibility(UInt32, String, Data)
    /// Token, events delivered, and why the rest were not (empty when all were).
    case agentInput(UInt32, UInt32, String)
    public static let magic = Data("NPAP".utf8)

    public static func decode(_ data: Data) throws -> Self {
        guard data.count >= 12, data.prefix(4) == magic,
              data[4] == 1, data[6] == 0, data[7] == 0 else { throw WindowWire.DecodeError.malformed }
        var r = Reader(data: data)
        let token = try r.number()
        guard [UInt8(3), 6].contains(data[5]) || token != 0 else { throw WindowWire.DecodeError.malformed }
        let reply: Self
        switch data[5] {
        case 1, 9: // 9 adds each entry's MimeType.
            let count = try r.number()
            guard token != 0, count <= 32 else { throw WindowWire.DecodeError.malformed }
            var apps: [GuestApplication] = []
            for _ in 0..<count {
                let id = try r.string(), name = try r.string(), comment = try r.string()
                let executable = try r.string(), wm = try r.string(), icon = try r.string()
                let types = data[5] == 9 ? try r.string() : ""
                guard !id.isEmpty, !id.contains("/") else { throw WindowWire.DecodeError.malformed }
                apps.append(GuestApplication(id: id, name: name,
                    comment: comment.isEmpty ? nil : comment, executable: executable,
                    startupWMClass: wm.isEmpty ? nil : wm, iconName: icon.isEmpty ? nil : icon,
                    mimeTypes: data[5] == 9 ? types.split(separator: ";").map(String.init) : nil))
            }
            reply = .batch(token, apps)
        case 2: reply = try .launched(token, Int32(bitPattern: r.number()), r.string())
        case 3:
            guard token == 0 else { throw WindowWire.DecodeError.malformed }
            reply = .changed
        case 4: reply = try .end(token, r.string())
        case 5:
            guard let format = ApplicationIconFormat(rawValue: try r.number()) else {
                throw WindowWire.DecodeError.malformed
            }
            reply = try .icon(token, format, r.bytes(limit: ApplicationClient.maximumSingleIconBytes))
        case 6:
            guard token == 0 else { throw WindowWire.DecodeError.malformed }
            reply = try .exited(Int32(bitPattern: r.number()), Int32(bitPattern: r.number()))
        case 7:
            reply = try .accessibility(token, r.string(), r.bytes(limit: GuestAccessibilityRequest.maximumReplySize))
        case 8: reply = try .agentInput(token, r.number(), r.string())
        default: throw WindowWire.DecodeError.malformed
        }
        guard r.offset == data.count else { throw WindowWire.DecodeError.malformed }
        return reply
    }
    private struct Reader {
        let data: Data
        var offset = 8
        mutating func number() throws -> UInt32 {
            guard data.count - offset >= 4 else { throw WindowWire.DecodeError.truncated }
            defer { offset += 4 }
            return data[offset..<offset + 4].reversed().reduce(0) { ($0 << 8) | UInt32($1) }
        }
        mutating func bytes(limit: Int) throws -> Data {
            let count = Int(try number())
            guard count <= limit, count <= data.count - offset else { throw WindowWire.DecodeError.malformed }
            defer { offset += count }
            return Data(data[offset..<offset + count])
        }
        mutating func string() throws -> String {
            guard let text = String(data: try bytes(limit: 1_048_576), encoding: .utf8), !text.contains("\0")
            else { throw WindowWire.DecodeError.malformed }
            return text
        }
    }
}
