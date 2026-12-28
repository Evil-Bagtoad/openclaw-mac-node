import Combine
import Foundation
import OpenClawKit

@MainActor protocol LookupPrompt {
    func ask(_ origin: String, _ names: [String], until deadline: ContinuousClock.Instant, action: Capability?) async -> PermissionGate.Answer
    func ask(_ origin: String, _ names: [String], until deadline: ContinuousClock.Instant) async -> PermissionGate.Answer
    func dismiss()
}

extension LookupPrompt {
    func ask(_ origin: String, _ names: [String], until deadline: ContinuousClock.Instant, action: Capability?) async -> PermissionGate.Answer {
        await ask(origin, names, until: deadline)
    }
}

@MainActor final class PermissionGate: ObservableObject {
    enum Mode: String, CaseIterable { case never = "Never", ask = "Ask every time", always = "Always allow" }
    enum Answer { case deny, once, quarterHour }
    struct Grant {
        let names: Set<String>?
        let end: ContinuousClock.Instant?
    }
    @Published private(set) var mode = Mode.never
    @Published private(set) var blocked = Set<String>()
    @Published private(set) var grant: Grant?
    @Published private(set) var online = false
    @Published private(set) var events = [AccessLog.Event]()
    @Published private(set) var logError: String?
    @Published private(set) var rules = [Scope: Mode]()
    @Published private(set) var temporaryRules = [Scope: Grant]()
    @Published private(set) var folders = [String: SelectedFolder]()
    @Published var actionError: String?
    private let native: any ActionBackend
    private var activeScope: Scope?
    private var timers = [Scope: Task<Void, Never>]()
    let log: AccessLog
    private let store: UserDefaults
    private let now: @Sendable () -> ContinuousClock.Instant
    private let probe: @Sendable (String) -> Bool
    private let afterProbe: (@Sendable () async -> Void)?
    private let prompt: any LookupPrompt
    private var permit: LookupPermit?
    private var pairing = UUID().uuidString
    private var origin = ""
    private var revision = 0
    private var current: String?
    private var expiry: Task<Void, Never>?
    private let key = "ClawLink.lookup.v1"

    init(log: AccessLog, store: UserDefaults = .standard, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         prompt: any LookupPrompt = ApprovalPanel(), native: (any ActionBackend)? = nil,
         afterProbe: (@Sendable () async -> Void)? = nil,
         probe: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) {
        self.log = log; self.afterProbe = afterProbe
        self.native = native ?? NativeActions(now: now)
        self.store = store; self.now = now; self.prompt = prompt; self.probe = probe
        refreshLog()
    }

    func bind(_ url: URL, fresh: Bool = false) {
        connection(false)
        rules = [:]; folders = [:]
        origin = url.absoluteString
        if !fresh, let data = store.dictionary(forKey: key), data["origin"] as? String == origin,
           let id = store.string(forKey: key + ".id"), UUID(uuidString: id) != nil,
           data["pairing"] as? String == id, let raw = data["mode"] as? String,
           let saved = Mode(rawValue: raw), let names = data["blocked"] as? [String],
           names.allSatisfy(Lookup.valid) {
            pairing = id; mode = saved; blocked = Set(names)
            if let savedRules = data["capabilities"] as? [String: String] {
                for (name, value) in savedRules {
                    guard let action = Capability(rawValue: name), !action.isFile, action != .terminal,
                          let setting = Mode(rawValue: value), setting != .always || !action.requiresConfirmation else { continue }
                    rules[Scope(action: action)] = setting
                }
            }
            if let commands = data["commands"] as? [String: String] {
                for (command, value) in commands where LocalAction.commands.contains(command) {
                    rules[Scope(action: .terminal, command: command)] = Mode(rawValue: value) ?? .never
                }
            }
        } else {
            pairing = UUID().uuidString; mode = .never; blocked = []
            store.set(pairing, forKey: key + ".id")
            save()
        }
    }

    private func save() {
        var savedRules = [String: String]()
        var commands = [String: String]()
        for (scope, value) in rules where !scope.action.isFile {
            if scope.action == .terminal {
                if let command = scope.command { commands[command] = value.rawValue }
            } else { savedRules[scope.action.rawValue] = value.rawValue }
        }
        store.set(["origin": origin, "pairing": pairing, "mode": mode.rawValue, "capabilities": savedRules, "commands": commands,
                   "blocked": blocked.sorted()] as [String: Any], forKey: key)
    }

    func beginRevocation() {
        native.beginRevocation()
        permit?.beginRevocation()
    }

    func forget() {
        beginRevocation()
        store.removeObject(forKey: key); store.removeObject(forKey: key + ".id")
        connection(false); origin = ""; mode = .never; blocked = []
        rules = [:]; folders = [:]
    }

    private func interrupt() {
        beginRevocation()
        permit?.revoke(); permit = nil
        native.stop()
        revision += 1; current = nil; activeScope = nil; prompt.dismiss()
    }

    private func invalidate(global: Bool = false) {
        if global || activeScope == nil { interrupt() }
        expiry?.cancel(); expiry = nil; grant = nil
    }

    func connection(_ connected: Bool) {
        beginRevocation()
        endSessions()
        invalidate(global: true); online = connected && !origin.isEmpty
    }

    private func endSessions() {
        for timer in timers.values { timer.cancel() }
        timers.removeAll(); temporaryRules.removeAll()
    }

    func revokeAll() {
        beginRevocation()
        rules = [:]; mode = .never; save()
        endSessions(); invalidate(global: true); folders = [:]
    }

    func addFolder(_ url: URL) throws {
        let folder = try SelectedFolder(url)
        removeFolder(folder.path)
        folders[folder.path] = folder
    }

    func removeFolder(_ path: String) {
        if activeScope?.folder == path { native.beginRevocation() }
        for action in Capability.allCases where action.isFile {
            configure(Scope(action: action, folder: path), .never)
        }
        folders[path] = nil
    }

    func configure(_ scope: Scope, _ value: Mode) {
        if activeScope == scope { native.beginRevocation() }
        timers.removeValue(forKey: scope)?.cancel(); temporaryRules[scope] = nil
        rules[scope] = value == .always && scope.requiresConfirmation ? .ask : value
        save()
        if activeScope == scope { interrupt() }
    }

    func allowTemporarily(_ scope: Scope, minutes: Int?) {
        guard online, !scope.requiresConfirmation else { return }
        configure(scope, .never)
        let end = minutes.map { now().advanced(by: .seconds($0 * 60)) }
        temporaryRules[scope] = Grant(names: nil, end: end)
        if let end {
            timers[scope] = Task { [weak self] in
                do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
                guard !Task.isCancelled else { return }
                self?.configure(scope, .never)
            }
        }
    }

    func cancel(_ id: String) {
        if current == id { interrupt() }
    }

    func select(_ value: Mode) {
        permit?.beginRevocation()
        mode = value; save(); invalidate()
    }
    func setBlocked(_ name: String, _ deny: Bool) {
        guard Lookup.valid(name) else { return }
        permit?.beginRevocation()
        if deny { blocked.insert(name.lowercased()) } else { blocked.remove(name.lowercased()) }
        save(); invalidate()
    }

    func temporary(minutes: Int?, names: Set<String>? = nil) {
        guard online else { return }
        select(names == nil ? .never : .ask)
        let end = minutes.map { now().advanced(by: .seconds($0 * 60)) }
        grant = Grant(names: names, end: end)
        if let end {
            expiry = Task { [weak self] in
                do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
                guard !Task.isCancelled else { return }
                self?.expireLookupGrant()
            }
        }
    }

    // Each covered request already enforces its own cutoff at every probe and before delivery.
    func expireLookupGrant() {
        guard let end = grant?.end, now() >= end else { return }
        grant = nil; expiry = nil
    }

    func refreshLog() {
        do { events = try log.latest(); logError = nil }
        catch { events = []; logError = "Reading activity: \(error.localizedDescription)" }
    }

    func invoke(_ request: BridgeInvokeRequest) async -> BridgeInvokeResponse {
        let names = Lookup.validated(request)
        func reply(_ payload: String? = nil, outcome: AccessLog.Outcome = .denied) -> BridgeInvokeResponse {
            let title = request.command == "system.which" ? "Executable lookup" : (Capability(rawValue: request.command)?.title ?? "Unknown request")
            let event = AccessLog.Event(time: Date(), outcome: payload == nil ? outcome : .completed, count: names?.count ?? 0, action: title)
            do { try log.append(event); refreshLog() }
            catch { logError = "Saving activity: \(error.localizedDescription)" }
            return .init(id: request.id, ok: payload != nil, payloadJSON: payload)
        }
        guard online, current == nil, !Task.isCancelled else { return reply() }
        let budget = min(request.timeoutMs ?? 15000, 15000)
        guard budget > 500 else { return reply() }
        let deadline = now().advanced(by: .milliseconds(budget - 500))
        let stamp = revision
        current = request.id
        defer { if stamp == revision { current = nil; permit = nil; activeScope = nil } }
        func valid() -> Bool {
            stamp == revision && online && !Task.isCancelled && now() < deadline
        }
        if request.command != "system.which" {
            guard let action = LocalAction(request) else { return reply() }
            let scope = action.scope
            activeScope = scope
            let folder = scope.folder.flatMap { folders[$0] }
            guard !scope.action.isFile || folder != nil else { return reply() }
            let rule = rules[scope] ?? .never
            let temporary = temporaryRules[scope]
            let cutoff = min(temporary?.end ?? deadline, deadline)
            if rule == .ask {
                let approvalEnd = scope.action == .microphone ? cutoff - .milliseconds(3250) : cutoff
                guard now() < approvalEnd else { return reply() }
                let answer = await prompt.ask(origin, [action.description], until: approvalEnd, action: scope.action)
                guard answer == .once, valid(), now() < approvalEnd else { return reply() }
            } else {
                guard !scope.requiresConfirmation, rule == .always || temporary != nil else { return reply() }
            }
            guard valid(), now() < cutoff else { return reply() }
            do {
                let result = try await native.perform(action, folder: folder, deadline: cutoff)
                guard valid(), now() < cutoff else { return reply(outcome: .withheld) }
                actionError = nil
                return reply(result)
            } catch ActionCompletion.withheld {
                return reply(outcome: .withheld)
            } catch {
                if !valid() || now() >= cutoff || error is CancellationError { return reply(outcome: .cancelled) }
                actionError = "\(scope.action.title): \(error.localizedDescription)"
                return reply(outcome: .failed)
            }
        }
        guard let names, names.allSatisfy({ !blocked.contains($0.lowercased()) }) else { return reply() }
        let covered = grant.map { g in
            (g.end.map { now() < $0 } ?? true) && (g.names.map { $0.isSuperset(of: names) } ?? true)
        } ?? false
        var extend = false
        if !covered && mode != .always {
            guard mode == .ask else { return reply() }
            let answer = await prompt.ask(origin, names, until: deadline)
            guard valid(), answer != .deny else { return reply() }
            extend = answer == .quarterHour
        }
        guard valid() else { return reply() }
        let cutoff = covered ? min(deadline, grant?.end ?? deadline) : deadline
        let ticket = LookupPermit(until: cutoff, now: now)
        permit = ticket
        let resolved = await Lookup.resolve(names, permit: ticket, probe: probe, afterProbe: afterProbe)
        guard valid(), now() < cutoff else { return reply(outcome: resolved == nil ? .cancelled : .withheld) }
        guard let payload = resolved else { return reply(outcome: .failed) }
        if extend { temporary(minutes: 15, names: Set(names)) }
        return reply(payload)
    }
}
