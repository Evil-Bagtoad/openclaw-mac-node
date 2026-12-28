import Foundation
import OpenClawKit

enum Capability: String, CaseIterable, Codable, Sendable {
    case info = "clawlink.system.info"
    case terminal = "clawlink.terminal.fixed"
    case read = "clawlink.file.read"
    case write = "clawlink.file.write"
    case delete = "clawlink.file.delete"
    case screen = "clawlink.screen.snapshot"
    case input = "clawlink.input"
    case clipboard = "clawlink.clipboard.read"
    case camera = "clawlink.camera.snap"
    case microphone = "clawlink.microphone.clip"
    case notify = "system.notify"

    var title: String {
        switch self {
        case .info: "System information"
        case .terminal: "Terminal commands"
        case .read: "Read file"
        case .write: "Write file"
        case .delete: "Delete file"
        case .screen: "Screen viewing"
        case .input: "Mouse and keyboard"
        case .clipboard: "Read clipboard"
        case .camera: "Camera photo"
        case .microphone: "Microphone clip"
        case .notify: "Notifications"
        }
    }

    var isFile: Bool { [.read, .write, .delete].contains(self) }
    var requiresConfirmation: Bool { ![.info, .notify, .read].contains(self) }
}

struct Scope: Hashable, Codable, Sendable {
    let action: Capability
    var folder: String? = nil
    var command: String? = nil

    var requiresConfirmation: Bool {
        if action == .terminal { return !LocalAction.commands.contains(command ?? "") }
        return action.requiresConfirmation
    }
}

struct LocalAction {
    let scope: Scope
    let fields: [String: String]
    let description: String

    init?(_ request: BridgeInvokeRequest) {
        guard let action = Capability(rawValue: request.command) else { return nil }
        let raw = request.paramsJSON ?? "{}"
        guard raw.utf8.count <= 65536,
              let fields = try? JSONDecoder().decode([String: String].self, from: Data(raw.utf8)),
              fields.values.allSatisfy({ !$0.contains("\0") }) else { return nil }
        self.fields = fields
        scope = Scope(action: action, folder: fields["folder"], command: fields["command"])
        let keys = Set(fields.keys)
        switch action {
        case .info, .screen, .clipboard, .camera, .microphone:
            guard keys.isEmpty else { return nil }
            switch action {
            case .info: description = "Share macOS version and processor count"
            case .screen: description = "Share a snapshot of the main display"
            case .clipboard: description = "Share the current clipboard text"
            case .camera: description = "Take and share one photo"
            default: description = "Record and share a three-second audio clip"
            }
        case .terminal:
            guard keys == ["command"], let value = fields["command"], Self.commands.contains(value) else { return nil }
            description = "Run and share output: \(value)"
        case .notify:
            guard keys == ["title", "body"], let title = fields["title"], let body = fields["body"],
                  (1...80).contains(title.count), body.count <= 300 else { return nil }
            description = "Show notification: \(title)\n\(body)"
        case .read, .write, .delete:
            guard keys == (action == .write ? Set(["folder", "name", "text"]) : Set(["folder", "name"])),
                  let folder = fields["folder"], folder.hasPrefix("/"), let name = fields["name"],
                  !name.hasPrefix("."), name.wholeMatch(of: /[A-Za-z0-9_+. \-]{1,160}/) != nil else { return nil }
            description = "\(action.title): \(folder)/\(name)" + (fields["text"].map { "\nNew contents:\n\($0)" } ?? "")
        case .input:
            if keys == ["key"], let key = fields["key"], Self.keys.keys.contains(key) {
                description = "Press \(key) in the front application"
            } else if keys == ["x", "y"], let x = Int(fields["x"] ?? ""), let y = Int(fields["y"] ?? ""),
                      (0...32768).contains(x), (41...32768).contains(y) {
                description = "Click the main display at (\(x), \(y))"
            } else { return nil }
        }
    }
    static let commands = ["/usr/bin/sw_vers", "/usr/bin/uptime", "/usr/bin/uname -m"]
    static let keys: [String: UInt16] = ["left": 123, "right": 124, "down": 125, "up": 126]
}
