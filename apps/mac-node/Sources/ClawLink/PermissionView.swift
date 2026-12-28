import SwiftUI
import AppKit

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
        guard pending == nil else { return .deny }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                token = id; pending = continuation
                let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 410, height: 280),
                                    styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
                panel.title = "ClawLink - executable lookup"
                panel.level = .floating; panel.hidesOnDeactivate = false
                panel.contentView = NSHostingView(rootView: VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: origin).font(.headline)
                    Text("Share installed paths for these names?")
                    ScrollView { Text(verbatim: names.joined(separator: "\n")).font(.body.monospaced()) }
                    HStack {
                        Button("Deny") { [weak self] in self?.finish(id, .deny) }.keyboardShortcut(.cancelAction)
                        Button("Allow once") { [weak self] in self?.finish(id, .once) }
                        Button("These names for 15 min") { [weak self] in self?.finish(id, .quarterHour) }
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
    @State private var name = ""
    var body: some View {
        Picker(gate.grant == nil ? "Executable lookup" : "After temporary access", selection: Binding(get: { gate.mode }, set: { gate.select($0) })) {
            ForEach(PermissionGate.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        if let grant = gate.grant {
            Text(grant.names == nil ? "Allowing all unblocked names" : "Allowing selected names").bold()
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let seconds = grant.end.map { max(0, ContinuousClock.now.duration(to: $0).components.seconds) }
                Text(seconds.map { "Temporary: \($0)s left" } ?? "Temporary: until disconnect")
            }
            if let names = grant.names {
                ScrollView { Text(verbatim: names.sorted().joined(separator: ", ")) }.frame(maxHeight: 58)
            }
            Button("End temporary access") { gate.select(gate.mode) }
        }
        Menu("Allow all unblocked names temporarily") {
            ForEach([5, 30, 60], id: \.self) { n in Button("\(n) minutes") { gate.temporary(minutes: n) } }
            Button("Until disconnect") { gate.temporary(minutes: nil) }
        }.disabled(!gate.online)
        DisclosureGroup("Blocked names (\(gate.blocked.count))") {
            HStack {
                TextField("Executable name", text: $name)
                Button("Block") { gate.setBlocked(name, true); name = "" }.disabled(!Lookup.valid(name))
            }
            ScrollView {
                ForEach(gate.blocked.sorted(), id: \.self) { item in
                    HStack { Text(verbatim: item); Spacer(); Button("Unblock") { gate.setBlocked(item, false) } }
                }
            }.frame(maxHeight: 88)
        }
        DisclosureGroup("Activity (\(gate.events.count))") {
            ScrollView {
                ForEach(gate.events) { event in
                    HStack {
                        Text(event.time, style: .time); Spacer()
                        Text(event.allowed ? "Allowed" : "Denied"); Text("\(event.count) names")
                    }
                }
            }.frame(maxHeight: 88)
            Button("Clear history") { gate.clear() }
        }
        Button("Revoke all permissions", role: .destructive) { gate.select(.never) }
    }
}
