import Foundation
import OpenClawKit

struct CommandRequest: Codable, Sendable {
    static let route = "clawlink.command.run"
    let executable: String
    let arguments: [String]
    let directory: String

    private static func path(_ value: String) -> Bool {
        value.hasPrefix("/") && (value == "/" || value.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." })
    }

    init?(json: String) {
        guard json.utf8.count <= 8192,
              let fields = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              Set(fields.keys) == ["executable", "arguments", "directory"],
              let request = try? JSONDecoder().decode(Self.self, from: Data(json.utf8)),
              Self.path(request.executable), request.executable != "/", Self.path(request.directory),
              request.arguments.count <= 64,
              ([request.executable, request.directory] + request.arguments).allSatisfy({ text in
                  text.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format }
              }) else { return nil }
        self = request
    }

    // Preserve byte identity and argument boundaries even for canonically equivalent Unicode strings.
    var key: String {
        let fields = [executable, directory] + arguments
        return "argv:" + fields.map { Data($0.utf8).base64EncodedString() }.joined(separator: ":")
    }

    static func fromKey(_ key: String) -> Self? {
        guard key.hasPrefix("argv:"), key.utf8.count <= 12000 else { return nil }
        let parts = key.dropFirst(5).split(separator: ":", omittingEmptySubsequences: false)
        let values = parts.compactMap { Data(base64Encoded: String($0)).flatMap { String(data: $0, encoding: .utf8) } }
        guard values.count == parts.count, values.count >= 2 else { return nil }
        let fields: [String: Any] = ["executable": values[0], "directory": values[1], "arguments": Array(values.dropFirst(2))]
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: .withoutEscapingSlashes),
              let request = Self(json: String(decoding: data, as: UTF8.self)), request.key == key else { return nil }
        return request
    }

    var display: String {
        let command = ([executable] + arguments).map { $0.debugDescription }.joined(separator: " ")
        return "\(command)\nIn: \(directory.debugDescription)"
    }
}

enum Capability: String, CaseIterable, Codable, Sendable {
    case info = "clawlink.system.info"
    case terminal = "clawlink.terminal.fixed"
    case browse = "clawlink.folder.list"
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
        case .browse: "Browse folders"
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

    var isFile: Bool { [.browse, .read, .write, .delete].contains(self) }
    var requiresConfirmation: Bool { ![.info, .notify, .read, .browse].contains(self) }
}

struct Scope: Hashable, Codable, Sendable {
    let action: Capability
    var folder: String? = nil
    var command: String? = nil

    var requiresConfirmation: Bool {
        if action == .terminal {
            guard let command else { return true }
            return !LocalAction.commands.contains(command) && CommandRequest.fromKey(command) == nil
        }
        return action.requiresConfirmation
    }
}

struct LocalAction {
    var folderPolicy = FolderPolicy()
    let scope: Scope
    let fields: [String: String]
    let description: String
    private(set) var invocation: CommandRequest?

    init?(_ request: BridgeInvokeRequest) {
        if request.command == CommandRequest.route {
            guard let raw = request.paramsJSON, let command = CommandRequest(json: raw),
                  CommandRequest.fromKey(command.key) != nil else { return nil }
            invocation = command
            fields = [:]
            scope = Scope(action: .terminal, command: command.key)
            description = command.display
            return
        }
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
        case .browse, .read, .write, .delete:
            guard keys == (action == .write ? Set(["folder", "name", "text"]) : Set(["folder", "name"])),
                  let folder = fields["folder"], folder.hasPrefix("/"), let name = fields["name"],
                  FolderPolicy.components(name, root: action == .browse) != nil else { return nil }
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
