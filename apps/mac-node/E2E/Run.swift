import AppKit
import Foundation
import OpenClawKit

@MainActor private final class FixturePrompt: LookupPrompt {
    func ask(_ origin: String, _ names: [String], until deadline: ContinuousClock.Instant) async -> PermissionGate.Answer { .once }
    func dismiss() {}
}

// CI replaces the app entry point in a disposable copy, never in the shipped binary.
@main struct Run {
    @MainActor static func main() async throws {
        guard let rootPath = ProcessInfo.processInfo.environment["CLAWLINK_E2E"] else { throw URLError(.badURL) }
        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        let port = try String(contentsOf: root.appending(path: "port"), encoding: .utf8)
        guard let number = UInt16(port), let url = URL(string: "ws://127.0.0.1:\(number)"),
              let store = UserDefaults(suiteName: UUID().uuidString),
              DeviceIdentityStore.configureStateDirectory(root) else { throw URLError(.badURL) }
        _ = NSApplication.shared
        let log = AccessLog(file: root.appending(path: "history.txt"))
        let gate = PermissionGate(log: log, store: store, prompt: FixturePrompt())
        gate.bind(url, fresh: true)
        let folder = root.appending(path: "files", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try gate.addFolder(folder)
        guard let path = gate.folders.keys.first else { throw CocoaError(.fileNoSuchFile) }
        try path.write(to: root.appending(path: "selected-path"), atomically: true, encoding: .utf8)
        for action in [Capability.write, .delete, .read] {
            gate.configure(Scope(action: action, folder: path), action == .read ? .always : .ask)
        }
        gate.configure(Scope(action: .info), .always)
        gate.configure(Scope(action: .terminal), .ask)
        let session = GatewayNodeSession()
        let options = GatewayConnectOptions(role: "node", scopes: [], scopesAreExplicit: true,
            caps: ["system"], commands: ["system.which"] + Capability.allCases.map(\.rawValue), permissions: [:], clientId: "openclaw-macos",
            clientMode: "node", clientDisplayName: "ClawLink test", deviceIdentityProfile: .node,
            allowStoredDeviceAuth: false, deviceAuthGatewayID: url.absoluteString)
        try await session.connect(url: url, connectOptions: options, sessionBox: nil,
            onConnected: { await gate.connection(true) }, onDisconnected: { _ in await gate.connection(false) },
            onInvoke: { request in
                let result = await gate.invoke(request)
                if request.id == "check-0" { await gate.select(.always) }
                if request.id == "check-1" { await gate.select(.never) }
                if request.id == "check-5" { await gate.configure(Scope(action: .read, folder: path), .never) }
                return result
            }, onInvokeCancel: { id in await gate.cancel(id) })
        let deadline = ContinuousClock.now + .seconds(15)
        while !FileManager.default.fileExists(atPath: root.appending(path: "complete").path) {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(50))
        }
        await session.disconnect()
        guard try log.latest().reversed().map(\.allowed) == [false, true, false, true, true, true, false, true, true],
              !FileManager.default.fileExists(atPath: folder.appending(path: "sample.txt").path) else { throw CocoaError(.fileReadCorruptFile) }
        try await log.export(to: root.appending(path: "export.txt"))
    }
}
