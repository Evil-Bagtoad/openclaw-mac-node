import Combine
import Synchronization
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
    private final class Delivery: Sendable {
        let revoked = Atomic(false)
    }
    private struct PendingDelivery {
        weak var ticket: Delivery?
        let id: String
        let scope: Scope?
        let override: Bool
        let fallback: Bool
    }
    private var pending: [PendingDelivery] = []

    private func revokeDeliveries(where matches: (PendingDelivery) -> Bool) {
        pending.removeAll { entry in
            guard let ticket = entry.ticket else { return true }
            guard matches(entry) else { return false }
            ticket.revoked.store(true, ordering: .releasing)
            return true
        }
    }
    enum Mode: String, CaseIterable { case never = "Never", ask = "Ask every time", always = "Always allow" }
    enum Answer { case deny, once, quarterHour, session, always, block }
    struct Grant {
        let names: Set<String>?
        let end: ContinuousClock.Instant?
    }
    @Published private(set) var mode = Mode.never
    @Published private(set) var blocked = Set<String>()
    @Published private(set) var grant: Grant?
    @Published private(set) var online = false
    @Published private(set) var drainingRevision: Int?
    @Published private(set) var stoppingCommand = false

    private func trackCommandExit() {
        guard !stoppingCommand, native.hasStoppingCommand else { return }
        stoppingCommand = true
        Task { [weak self] in
            while self?.native.hasStoppingCommand == true {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
            self?.stoppingCommand = false
        }
    }
    @Published private(set) var events = [AccessLog.Event]()
    @Published private(set) var logError: String?
    @Published private(set) var rules = [Scope: Mode]()
    @Published private(set) var temporaryRules = [Scope: Grant]()
    @Published private(set) var allCommandsUntil: ContinuousClock.Instant?
    @Published private(set) var askForNewCommands = false
    @Published private(set) var commandContext = UUID()
    private var allCommandsTimer: Task<Void, Never>?
    private var usingOverride = false
    @Published private(set) var folders = [String: SelectedFolder]()
    @Published private(set) var folderPolicies = [String: FolderPolicy]()
    @Published var actionError: String?
    private let native: any ActionBackend
    private var activeScope: Scope?
    private var timers = [Scope: Task<Void, Never>]()
    let log: AccessLog
    private let store: UserDefaults
    private let now: @Sendable () -> ContinuousClock.Instant
    private let probe: @Sendable (String) -> Bool
    private let afterProbe: (@Sendable () async -> Void)?
    private let afterActivity: @MainActor () -> Void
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
         afterActivity: @escaping @MainActor () -> Void = {},
         probe: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) {
        self.log = log; self.afterProbe = afterProbe
        self.afterActivity = afterActivity
        self.native = native ?? NativeActions(now: now)
        self.store = store; self.now = now; self.prompt = prompt; self.probe = probe
        refreshLog()
    }

    func bind(_ url: URL, fresh: Bool = false) {
        connection(false)
        rules = [:]; folders = [:]; folderPolicies = [:]; askForNewCommands = false
        origin = url.absoluteString
        if !fresh, let data = store.dictionary(forKey: key), data["origin"] as? String == origin,
           let id = store.string(forKey: key + ".id"), UUID(uuidString: id) != nil,
           data["pairing"] as? String == id, let raw = data["mode"] as? String,
           let saved = Mode(rawValue: raw), let names = data["blocked"] as? [String],
           names.allSatisfy(Lookup.valid) {
            pairing = id; mode = saved; blocked = Set(names)
            askForNewCommands = data["askForNewCommands"] as? Bool ?? false
            if let savedRules = data["capabilities"] as? [String: String] {
                for (name, value) in savedRules {
                    guard let action = Capability(rawValue: name), !action.isFile, action != .terminal,
                          let setting = Mode(rawValue: value), setting != .always || !action.requiresConfirmation else { continue }
                    rules[Scope(action: action)] = setting
                }
            }
            if let commands = data["commands"] as? [String: String] {
                for (command, value) in commands where LocalAction.commands.contains(command) || CommandRequest.fromKey(command) != nil {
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
                   "askForNewCommands": askForNewCommands, "blocked": blocked.sorted()] as [String: Any], forKey: key)
    }

    func beginRevocation() {
        revokeDeliveries { _ in true }
        stopAdmission()
    }

    private func stopAdmission() {
        native.beginRevocation()
        permit?.beginRevocation()
    }

    func forget() {
        beginRevocation()
        store.removeObject(forKey: key); store.removeObject(forKey: key + ".id")
        connection(false); origin = ""; mode = .never; blocked = []; askForNewCommands = false
        rules = [:]; folders = [:]; folderPolicies = [:]
    }

    private func interrupt() {
        stopAdmission()
        // Close admission first. Only the interrupted worker can clear its drain marker.
        if current != nil && (permit?.hasAdmittedProbe == true || native.hasAdmittedFileOperation) {
            drainingRevision = revision
        }
        permit = nil
        native.stop()
        trackCommandExit()
        revision += 1; current = nil; activeScope = nil; usingOverride = false; prompt.dismiss()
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
        commandContext = UUID()
        allCommandsTimer?.cancel(); allCommandsTimer = nil; allCommandsUntil = nil
        for timer in timers.values { timer.cancel() }
        timers.removeAll(); temporaryRules.removeAll()
    }

    func revokeAll() {
        beginRevocation()
        rules = [:]; mode = .never; askForNewCommands = false; save()
        endSessions(); invalidate(global: true); folders = [:]; folderPolicies = [:]
    }

    var commandKeys: [String] {
        let saved = rules.keys.compactMap { $0.action == .terminal ? $0.command : nil }
        return LocalAction.commands + saved.filter { !LocalAction.commands.contains($0) }.sorted()
    }

    func setNewCommandPrompts(_ enabled: Bool) {
        guard enabled != askForNewCommands else { return }
        commandContext = UUID()
        askForNewCommands = enabled
        if !enabled { revokeDeliveries { $0.fallback } }
        if !enabled, let scope = activeScope, scope.action == .terminal,
           rules[scope] == nil, !usingOverride { interrupt() }
        save()
    }

    func allowAllCommands(minutes: Int, context: UUID) {
        guard online, context == commandContext, [5, 30, 60].contains(minutes), allCommandsUntil == nil else { return }
        let end = now() + .seconds(minutes * 60)
        allCommandsUntil = end
        allCommandsTimer = Task { [weak self] in
            do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
            guard let self, !Task.isCancelled, self.allCommandsUntil == end else { return }
            self.endAllCommands()
        }
    }

    func endAllCommands() {
        commandContext = UUID()
        guard allCommandsUntil != nil else { return }
        revokeDeliveries { $0.override }
        allCommandsTimer?.cancel(); allCommandsTimer = nil; allCommandsUntil = nil
        if usingOverride { interrupt() }
    }

    func removeCommand(_ scope: Scope) {
        guard scope.action == .terminal else { return }
        configure(scope, .never)
        rules.removeValue(forKey: scope); save()
    }

    func addFolder(_ url: URL) throws {
        let folder = try SelectedFolder(url)
        guard folders[folder.path] == nil else { throw POSIXError(.EEXIST) }
        guard !folderPolicies.contains(where: { $0.value.recursive && folder.path.lowercased().hasPrefix($0.key.lowercased() + "/") }) else {
            throw FolderError.overlap
        }
        folderPolicies[folder.path] = FolderPolicy()
        folders[folder.path] = folder
    }

    enum FolderError: LocalizedError {
        case overlap
        var errorDescription: String? { "Remove the separate child share or turn off Include subfolders on the parent first." }
    }

    func setFolderPolicy(_ policy: FolderPolicy, for path: String) throws {
        guard folders[path] != nil else { throw POSIXError(.ENOENT) }
        if policy.recursive && folders.keys.contains(where: { $0.lowercased().hasPrefix(path.lowercased() + "/") }) {
            throw FolderError.overlap
        }
        guard folderPolicies[path] != policy else { return }
        revokeDeliveries { $0.scope?.folder == path }
        if activeScope?.folder == path { interrupt() }
        folderPolicies[path] = policy
    }

    func removeFolder(_ path: String) {
        if activeScope?.folder == path { native.beginRevocation() }
        for action in Capability.allCases where action.isFile {
            configure(Scope(action: action, folder: path), .never)
        }
        folders[path] = nil
        folderPolicies[path] = nil
    }

    func configure(_ scope: Scope, _ value: Mode) {
        revokeDeliveries { $0.scope == scope }
        if scope.action == .terminal { endAllCommands() }
        if activeScope == scope { native.beginRevocation() }
        timers.removeValue(forKey: scope)?.cancel(); temporaryRules[scope] = nil
        rules[scope] = value == .always && scope.requiresConfirmation ? .ask : value
        save()
        if activeScope == scope { interrupt() }
    }

    func allowTemporarily(_ scope: Scope, minutes: Int?) {
        guard online, !scope.requiresConfirmation else { return }
        configure(scope, .never)
        scheduleGrant(scope, minutes: minutes)
    }

    private func scheduleGrant(_ scope: Scope, minutes: Int?) {
        timers.removeValue(forKey: scope)?.cancel()
        let end = minutes.map { now().advanced(by: .seconds($0 * 60)) }
        temporaryRules[scope] = Grant(names: nil, end: end)
        if let end {
            timers[scope] = Task { [weak self] in
                do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
                guard !Task.isCancelled else { return }
                guard let self, self.temporaryRules[scope]?.end == end else { return }
                self.timers[scope] = nil; self.temporaryRules[scope] = nil
                if self.activeScope == scope && !self.usingOverride { self.interrupt() }
            }
        }
    }

    func cancel(_ id: String) {
        revokeDeliveries { $0.id == id }
        if current == id { interrupt() }
    }

    func select(_ value: Mode) {
        revokeDeliveries { $0.scope == nil }
        permit?.beginRevocation()
        mode = value; save(); endAllCommands(); invalidate()
    }
    func setBlocked(_ name: String, _ deny: Bool) {
        guard Lookup.valid(name) else { return }
        revokeDeliveries { $0.scope == nil }
        commandContext = UUID()
        permit?.beginRevocation()
        if deny { blocked.insert(name.lowercased()) } else { blocked.remove(name.lowercased()) }
        save(); invalidate()
    }

    func temporary(minutes: Int?, names: Set<String>? = nil) {
        guard online else { return }
        select(names == nil ? .never : .ask)
        scheduleLookupGrant(minutes: minutes, names: names)
    }

    private func scheduleLookupGrant(minutes: Int?, names: Set<String>?) {
        expiry?.cancel(); expiry = nil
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
        func record(_ outcome: AccessLog.Outcome) {
            let category = request.command == CommandRequest.route ? Capability.terminal : Capability(rawValue: request.command)
            let title = request.command == "system.which" ? "Executable lookup" : (category?.title ?? "Unknown request")
            let event = AccessLog.Event(time: Date(), outcome: outcome, count: names?.count ?? 0, action: title)
            do { try log.append(event); refreshLog() }
            catch { logError = "Saving activity: \(error.localizedDescription)" }
        }
        func reply(outcome: AccessLog.Outcome = .denied) -> BridgeInvokeResponse {
            record(outcome)
            return .init(id: request.id, ok: false, payloadJSON: nil)
        }
        if let end = allCommandsUntil, now() >= end { endAllCommands() }
        guard online, current == nil, drainingRevision == nil, !stoppingCommand, !native.hasStoppingCommand,
              !Task.isCancelled else { return reply() }
        let budget = min(request.timeoutMs ?? 15000, 15000)
        guard budget > 500 else { return reply() }
        let deadline = now().advanced(by: .milliseconds(budget - 500))
        let stamp = revision
        current = request.id
        defer {
            trackCommandExit()
            if drainingRevision == stamp { drainingRevision = nil }
            if stamp == revision { current = nil; permit = nil; activeScope = nil; usingOverride = false }
        }
        func valid() -> Bool {
            stamp == revision && online && !Task.isCancelled && now() < deadline
        }
        func deliver(_ payload: String, until cutoff: ContinuousClock.Instant) -> BridgeInvokeResponse {
            record(.completed)
            afterActivity()
            // Logging can outlast a short grant. Completion is not a delivery receipt.
            guard valid(), now() < cutoff else {
                return .init(id: request.id, ok: false, payloadJSON: nil)
            }
            let ticket = Delivery()
            pending.removeAll { $0.ticket == nil }
            let fallback = activeScope.map { $0.action == .terminal && rules[$0] == nil && !usingOverride } ?? false
            pending.append(.init(ticket: ticket, id: request.id, scope: activeScope, override: usingOverride, fallback: fallback))
            return BridgeInvokeResponse(id: request.id, ok: true, payloadJSON: payload).checkingDelivery { [now = self.now] in
                now() < cutoff && !ticket.revoked.load(ordering: .acquiring)
            }
        }
        if request.command != "system.which" {
            guard var action = LocalAction(request) else { return reply() }
            let scope = action.scope
            activeScope = scope
            let folder = scope.folder.flatMap { folders[$0] }
            if scope.action.isFile {
                guard let folder, let policy = folderPolicies[folder.path], let name = action.fields["name"],
                      policy.permits(name, action: scope.action, directory: scope.action == .browse) else { return reply() }
                action.folderPolicy = policy
            }
            // A delayed timer for the previous grant must not dismiss a fresh prompt.
            if let end = temporaryRules[scope]?.end, now() >= end {
                timers.removeValue(forKey: scope)?.cancel()
                temporaryRules[scope] = nil
            }
            let temporary = temporaryRules[scope]
            let fallback: Mode = action.invocation != nil && askForNewCommands ? .ask : .never
            let saved = rules[scope] ?? fallback
            let independent = saved == .always || (temporary != nil && (temporary?.end ?? deadline) >= min(allCommandsUntil ?? deadline, deadline))
            let overrideEnd = scope.action == .terminal && !independent ? allCommandsUntil : nil
            usingOverride = overrideEnd != nil
            let rule: Mode = usingOverride || temporary != nil ? .always : saved
            let cutoff = min(overrideEnd ?? temporary?.end ?? deadline, deadline)
            if rule == .ask {
                let approvalEnd = scope.action == .microphone ? cutoff - .milliseconds(3250) : cutoff
                guard now() < approvalEnd else { return reply() }
                let answer = await prompt.ask(origin, [action.description], until: approvalEnd, action: scope.action)
                guard valid(), now() < approvalEnd else { return reply() }
                if scope.action == .terminal {
                    switch answer {
                    case .deny: return reply()
                    case .once: break
                    case .always, .block:
                        commandContext = UUID()
                        rules[scope] = answer == .block ? .never : .always
                        save()
                        if answer == .block {
                            revokeDeliveries { $0.scope == scope }
                            return reply()
                        }
                    case .quarterHour, .session:
                        rules[scope] = .ask; save()
                        scheduleGrant(scope, minutes: answer == .session ? nil : 15)
                    }
                } else if answer != .once { return reply() }
            } else {
                guard !scope.requiresConfirmation, rule == .always || temporary != nil else { return reply() }
            }
            guard valid(), now() < cutoff else { return reply() }
            do {
                let result = try await native.perform(action, folder: folder, deadline: cutoff)
                guard valid(), now() < cutoff else { return reply(outcome: .withheld) }
                actionError = nil
                return deliver(result, until: cutoff)
            } catch ActionCompletion.withheld {
                return reply(outcome: .withheld)
            } catch {
                if !valid() || now() >= cutoff || error is CancellationError { return reply(outcome: .cancelled) }
                actionError = "\(scope.action.title): \(error.localizedDescription)"
                return reply(outcome: .failed)
            }
        }
        guard let names else { return reply() }
        let excluded = names.contains { blocked.contains($0.lowercased()) }
        guard !excluded || allCommandsUntil != nil else { return reply() }
        let covered = grant.map { g in
            (g.end.map { now() < $0 } ?? true) && (g.names.map { $0.isSuperset(of: names) } ?? true)
        } ?? false
        var extend = false
        let independent = !excluded && (mode == .always || (covered && (grant?.end ?? deadline) >= min(allCommandsUntil ?? deadline, deadline)))
        let overrideEnd = independent ? nil : allCommandsUntil
        usingOverride = overrideEnd != nil
        if !usingOverride && !covered && mode != .always {
            guard mode == .ask else { return reply() }
            let answer = await prompt.ask(origin, names, until: deadline)
            guard valid(), answer == .once || answer == .quarterHour else { return reply() }
            extend = answer == .quarterHour
        }
        guard valid() else { return reply() }
        let cutoff = min(deadline, overrideEnd ?? (covered ? grant?.end : nil) ?? deadline)
        let ticket = LookupPermit(until: cutoff, now: now)
        permit = ticket
        let resolved = await Lookup.resolve(names, permit: ticket, probe: probe, afterProbe: afterProbe)
        guard valid(), now() < cutoff else { return reply(outcome: resolved == nil ? .cancelled : .withheld) }
        guard let payload = resolved else { return reply(outcome: .failed) }
        if extend { scheduleLookupGrant(minutes: 15, names: Set(names)) }
        return deliver(payload, until: cutoff)
    }
}
