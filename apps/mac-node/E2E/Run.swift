import AppKit
import Foundation
import OpenClawKit
import Synchronization

private final class SocketCheck: Sendable {
    let calls = Mutex(0)
    func allowFirstOnly() -> Bool {
        calls.withLock { count in count += 1; return count == 1 }
    }
}

@MainActor private final class FixturePrompt: LookupPrompt {
    private let panel = ApprovalPanel()
    private(set) var cancelledID: String?
    var visible: Bool {
        NSApp.windows.contains { $0 is NSPanel && $0.title == "ClawLink - Executable lookup" && $0.isVisible }
    }
    func ask(_ origin: String, _ names: [String], until deadline: ContinuousClock.Instant) async -> PermissionGate.Answer {
        await panel.ask(origin, names, until: deadline)
    }
    func ask(_ origin: String, _ names: [String], until deadline: ContinuousClock.Instant, action: Capability?) async -> PermissionGate.Answer {
        .once
    }
    func dismiss() { panel.dismiss() }
    func cancel(_ id: String, gate: PermissionGate) {
        cancelledID = id
        gate.cancel(id)
    }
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
        ClawLinkHelp.show()
        guard let help = NSApp.windows.first(where: { $0.title == "ClawLink Help" && $0.isVisible }) else {
            throw NSError(domain: "ClawLinkFixture", code: 2, userInfo: [NSLocalizedDescriptionKey: "Help window failed to open"])
        }
        help.close()
        ClawLinkHelp.show()
        guard help.isVisible else {
            throw NSError(domain: "ClawLinkFixture", code: 3, userInfo: [NSLocalizedDescriptionKey: "Help window failed to reopen"])
        }
        help.close()
        let log = AccessLog(file: root.appending(path: "history.txt"))
        let prompt = FixturePrompt()
        let gate = PermissionGate(log: log, store: store, prompt: prompt)
        gate.bind(url, fresh: true)
        gate.setNewCommandPrompts(true)
        let folder = root.appending(path: "files", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try gate.addFolder(folder)
        guard let path = gate.folders.keys.first else { throw CocoaError(.fileNoSuchFile) }
        var policy = FolderPolicy(); policy.recursive = true
        try gate.setFolderPolicy(policy, for: path)
        let nested = folder.appending(path: "project/src")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try "fixture".write(to: nested.appending(path: ".env.local"), atomically: true, encoding: .utf8)
        gate.configure(Scope(action: .browse, folder: path), .always)
        try path.write(to: root.appending(path: "selected-path"), atomically: true, encoding: .utf8)
        for action in [Capability.write, .delete, .read] {
            gate.configure(Scope(action: action, folder: path), action == .read ? .always : .ask)
        }
        gate.configure(Scope(action: .info), .always)
        gate.configure(Scope(action: .terminal, command: "/usr/bin/uname -m"), .ask)
        let session = GatewayNodeSession(trackAllInvokeCancellations: true)
        let options = GatewayConnectOptions(role: "node", scopes: [], scopesAreExplicit: true,
            caps: ["system"], commands: ["system.which", CommandRequest.route] + Capability.allCases.map(\.rawValue), permissions: [:], clientId: "openclaw-macos",
            clientMode: "node", clientDisplayName: "ClawLink test", deviceIdentityProfile: .node,
            allowStoredDeviceAuth: false, deviceAuthGatewayID: url.absoluteString)
        let socketCheck = SocketCheck()
        try await session.connect(url: url, connectOptions: options, sessionBox: nil,
            onConnected: { await gate.connection(true) }, onDisconnected: { _ in await gate.connection(false) },
            onInvoke: { request in
                let result = await gate.invoke(request)
                if request.id == "check-0" { await gate.select(.always) }
                if request.id == "check-2" { await gate.select(.never) }
                if request.id == "check-6" { await gate.configure(Scope(action: .read, folder: path), .never) }
                if request.id == "check-2" || request.id == "check-6" { precondition(result.ok && result.payloadJSON != nil) }
                if request.id == "check-8" { await gate.select(.ask) }
                if request.id == "check-11" {
                    precondition(result.ok && result.payloadJSON != nil)
                    return result.checkingDelivery { socketCheck.allowFirstOnly() && result.deliveryAllowed?() == true }
                }
                return result
            }, onInvokeCancel: { id in await prompt.cancel(id, gate: gate) })
        let deadline = ContinuousClock.now + .seconds(15)
        var presented = false
        while !FileManager.default.fileExists(atPath: root.appending(path: "complete").path) {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            if !presented && prompt.visible {
                presented = true
                try "ready".write(to: root.appending(path: "prompt-ready"), atomically: true, encoding: .utf8)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard presented, prompt.cancelledID == "check-9", !prompt.visible, gate.grant == nil else {
            throw NSError(domain: "ClawLinkFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Lookup cancellation did not dismiss the panel cleanly"])
        }
        await session.disconnect()
        guard socketCheck.calls.withLock({ $0 }) == 2,
              try log.latest().reversed().map(\.allowed) == [true, true, true, true, true, true, false, true, true, true],
              !FileManager.default.fileExists(atPath: nested.appending(path: "sample.txt").path) else { throw CocoaError(.fileReadCorruptFile) }
        try await log.export(to: root.appending(path: "export.txt"))
    }
}
