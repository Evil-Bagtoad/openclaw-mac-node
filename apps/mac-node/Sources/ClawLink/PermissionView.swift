import SwiftUI
import AppKit
import AVFoundation
import UserNotifications

func remainingTime(_ duration: Duration) -> String {
    let parts = max(.zero, duration).components
    let seconds = parts.seconds + (parts.attoseconds > 0 ? 1 : 0)
    return String(format: "%lldm %02llds remaining", seconds / 60, seconds % 60)
}

@MainActor final class ApprovalPanel: LookupPrompt {
    typealias Answer = PermissionGate.Answer
    private var pending: CheckedContinuation<Answer, Never>?
    private var window: NSPanel?
    private var token: UUID?
    private var timer: Task<Void, Never>?

    func dismiss() { finish(token, .deny) }
    private func finish(_ id: UUID?, _ answer: Answer) {
        guard token == id, let pending else { return }
        self.pending = nil; token = nil; timer?.cancel(); timer = nil
        window?.orderOut(nil); window = nil
        pending.resume(returning: answer)
    }

    func ask(_ origin: String, _ names: [String], until deadline: ContinuousClock.Instant) async -> Answer {
        await ask(origin, names, until: deadline, action: nil)
    }

    func ask(_ origin: String, _ names: [String], until deadline: ContinuousClock.Instant, action: Capability?) async -> Answer {
        guard pending == nil else { return .deny }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                token = id; pending = continuation
                let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 410, height: 280),
                                    styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
                panel.title = "ClawLink - " + (action?.title ?? "Executable lookup")
                panel.level = .floating; panel.hidesOnDeactivate = false
                panel.contentView = NSHostingView(rootView: VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: origin).font(.headline)
                    Text(action?.title ?? "Share installed paths for these names?")
                    ScrollView { Text(verbatim: names.joined(separator: "\n")).font(.body.monospaced()) }
                    HStack {
                        Button("Deny") { [weak self] in self?.finish(id, .deny) }.keyboardShortcut(.cancelAction)
                        Button("Allow once") { [weak self] in self?.finish(id, .once) }
                        if action == nil { Button("These names for 15 min") { [weak self] in self?.finish(id, .quarterHour) } }
                    }
                }.padding().frame(width: 410, height: 280))
                window = panel; panel.center(); panel.orderFrontRegardless()
                timer = Task { [weak self] in
                    do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                    self?.finish(id, .deny)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(id, .deny) }
        }
    }
}

struct PermissionView: View {
    @ObservedObject var gate: PermissionGate
    var body: some View {
        Text("Commands").bold()
        HStack {
            Text("which").monospaced(); Spacer()
            if let grant = gate.grant {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(grant.end.map { remainingTime(ContinuousClock.now.duration(to: $0)) } ?? "Session")
                        .font(.caption).monospacedDigit()
                }
                Button("Revoke") { gate.select(gate.mode) }
            } else {
                Menu(gate.mode.rawValue) {
                    ForEach(PermissionGate.Mode.allCases, id: \.self) { mode in
                        Button(mode.rawValue) { gate.select(mode) }
                    }
                    ForEach([5, 30, 60], id: \.self) { n in
                        Button("\(n) minutes") { gate.temporary(minutes: n) }.disabled(!gate.online)
                    }
                    Button("Until disconnect") { gate.temporary(minutes: nil) }.disabled(!gate.online)
                }.frame(width: 150)
            }
        }
        if let names = gate.grant?.names {
            Text(verbatim: "which: " + names.sorted().joined(separator: ", ")).font(.caption)
        }
        if !gate.blocked.isEmpty {
            DisclosureGroup("Saved which exclusions") {
                ForEach(gate.blocked.sorted(), id: \.self) { item in
                    HStack { Text(verbatim: item); Spacer(); Button("Unblock") { gate.setBlocked(item, false) } }
                }
            }
        }
        ForEach(LocalAction.commands, id: \.self) { command in
            ScopeRow(gate: gate, scope: Scope(action: .terminal, command: command))
        }
        Divider()
        Text("Mac permissions").bold()
        if let error = gate.actionError { Text(error).foregroundStyle(.red).font(.caption) }
        ForEach(Capability.allCases.filter { !$0.isFile && $0 != .terminal }, id: \.self) { action in
            ScopeRow(gate: gate, scope: Scope(action: action))
        }
        Divider()
        HStack {
            Text("Folders").bold(); Spacer()
            Button("Add folder…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
                if panel.runModal() == .OK, let url = panel.url {
                    do { try gate.addFolder(url) } catch { gate.actionError = error.localizedDescription }
                }
            }
        }
        Text("Choose folders for this app session.").font(.caption)
        ForEach(gate.folders.keys.sorted(), id: \.self) { path in
            HStack { Text(verbatim: path).font(.caption); Spacer(); Button("Remove") { gate.removeFolder(path) } }
            ForEach(Capability.allCases.filter(\.isFile), id: \.self) { action in
                ScopeRow(gate: gate, scope: Scope(action: action, folder: path))
            }
        }
    }
}

struct ScopeRow: View {
    @ObservedObject var gate: PermissionGate
    let scope: Scope
    var body: some View {
        HStack {
            if let command = scope.command {
                Text(verbatim: command).font(.caption.monospaced()).textSelection(.enabled)
            } else { Text(scope.action.title) }
            Spacer()
            if [.camera, .microphone, .screen, .notify, .input].contains(scope.action) {
                Button {
                    Task {
                        do {
                            let granted: Bool
                            switch scope.action {
                            case .camera: granted = await AVCaptureDevice.requestAccess(for: .video)
                            case .microphone: granted = await AVCaptureDevice.requestAccess(for: .audio)
                            case .screen: granted = CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
                            case .notify: granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
                            case .input: granted = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                            default: return
                            }
                            gate.actionError = granted ? nil : "Review \(scope.action.title) in System Settings."
                        } catch { gate.actionError = error.localizedDescription }
                    }
                } label: { Image(systemName: "lock.shield") }.help("Set up macOS access for \(scope.action.title)")
            }
            if let grant = gate.temporaryRules[scope] {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(grant.end.map { remainingTime(ContinuousClock.now.duration(to: $0)) } ?? "Session")
                        .font(.caption).monospacedDigit().fixedSize(horizontal: false, vertical: true)
                }
                Button("Revoke") { gate.configure(scope, .never) }
            } else {
                Menu((gate.rules[scope] ?? .never).rawValue) {
                    Button("Never") { gate.configure(scope, .never) }
                    Button("Ask every time") { gate.configure(scope, .ask) }
                    if !scope.requiresConfirmation {
                        Button(scope.action.isFile ? "Allow while open" : "Always allow") { gate.configure(scope, .always) }
                        ForEach([5, 30, 60], id: \.self) { n in
                            Button("\(n) minutes") { gate.allowTemporarily(scope, minutes: n) }.disabled(!gate.online)
                        }
                        Button("Until disconnect") { gate.allowTemporarily(scope, minutes: nil) }.disabled(!gate.online)
                    }
                }.frame(width: 150)
            }
        }.padding(.vertical, 3)
    }
}

struct ActivityView: View {
    @ObservedObject var gate: PermissionGate
    @State private var exporting = false
    @State private var status: String?

    var body: some View {
        if let error = gate.logError { Text(error).foregroundStyle(.red).font(.caption) }
        DisclosureGroup("Activity · Latest 10") {
            ScrollView {
                ForEach(gate.events) { event in
                    HStack {
                        Text(event.time, format: .dateTime.month().day().hour().minute()); Spacer()
                        Text(event.action); Text(event.outcome.rawValue)
                    }
                }
            }.frame(maxHeight: 88)
            HStack {
                Button("Export full log…") { export() }.disabled(exporting || gate.events.isEmpty && gate.logError == nil)
                Spacer()
                Button {
                    do {
                        try gate.log.prepare()
                        let file = gate.log.file
                        if FileManager.default.fileExists(atPath: file.path) {
                            NSWorkspace.shared.activateFileViewerSelecting([file])
                        } else if !NSWorkspace.shared.open(file.deletingLastPathComponent()) {
                            status = "Finder could not open the log folder."
                        }
                    } catch { status = error.localizedDescription }
                } label: { Label("Show in Finder", systemImage: "folder") }.help("Reveal access.txt in Finder")
            }
            Text("To delete history, move this file to Trash:").font(.caption)
            Text(verbatim: (gate.log.file.path as NSString).abbreviatingWithTildeInPath)
                .font(.caption.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if let status { Text(status).font(.caption) }
        }
        .onAppear { gate.refreshLog() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in gate.refreshLog() }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "ClawLink-access.txt"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let target = panel.url else { return }
        exporting = true; status = "Exporting…"
        Task {
            defer { exporting = false }
            do { try await gate.log.export(to: target); status = "Exported \(target.lastPathComponent)" }
            catch { status = "Export failed: \(error.localizedDescription)" }
        }
    }
}
