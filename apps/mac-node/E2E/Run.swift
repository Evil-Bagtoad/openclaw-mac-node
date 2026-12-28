import AppKit
import Foundation
import OpenClawKit

// CI replaces the app entry point in a disposable copy, never in the shipped binary.
@main struct Run {
    @MainActor static func main() async throws {
        guard let path = ProcessInfo.processInfo.environment["CLAWLINK_E2E"] else { throw URLError(.badURL) }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let port = try String(contentsOf: root.appending(path: "port"), encoding: .utf8)
        guard let number = UInt16(port), let url = URL(string: "ws://127.0.0.1:\(number)"),
              let store = UserDefaults(suiteName: UUID().uuidString),
              DeviceIdentityStore.configureStateDirectory(root) else { throw URLError(.badURL) }
        _ = NSApplication.shared
        let log = AccessLog(file: root.appending(path: "history.txt"))
        let gate = PermissionGate(log: log, store: store)
        gate.bind(url, fresh: true)
        let session = GatewayNodeSession()
        let options = GatewayConnectOptions(role: "node", scopes: [], scopesAreExplicit: true,
            caps: ["system"], commands: ["system.which"], permissions: [:], clientId: "openclaw-macos",
            clientMode: "node", clientDisplayName: "ClawLink test", deviceIdentityProfile: .node,
            allowStoredDeviceAuth: false, deviceAuthGatewayID: url.absoluteString)
        try await session.connect(url: url, connectOptions: options, sessionBox: nil,
            onConnected: { await gate.connection(true) }, onDisconnected: { _ in await gate.connection(false) },
            onInvoke: { request in
                let result = await gate.invoke(request)
                if request.id == "check-0" { await gate.select(.always) }
                if request.id == "check-1" { await gate.select(.never) }
                return result
            })
        let deadline = ContinuousClock.now + .seconds(15)
        while !FileManager.default.fileExists(atPath: root.appending(path: "complete").path) {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(50))
        }
        await session.disconnect()
        guard try log.latest().map(\.allowed) == [false, true, false] else { throw CocoaError(.fileReadCorruptFile) }
        try await log.export(to: root.appending(path: "export.txt"))
    }
}
