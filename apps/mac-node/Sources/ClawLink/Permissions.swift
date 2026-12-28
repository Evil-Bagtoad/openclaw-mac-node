import Combine
import Foundation
import OpenClawKit

@MainActor protocol LookupPrompt {
    func ask(_ origin: String, _ names: [String], until deadline: ContinuousClock.Instant) async -> PermissionGate.Answer
    func dismiss()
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
         prompt: any LookupPrompt = ApprovalPanel(),
         afterProbe: (@Sendable () async -> Void)? = nil,
         probe: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) {
        self.log = log; self.afterProbe = afterProbe
        self.store = store; self.now = now; self.prompt = prompt; self.probe = probe
        refreshLog()
    }

    func bind(_ url: URL, fresh: Bool = false) {
        connection(false)
        origin = url.absoluteString
        if !fresh, let data = store.dictionary(forKey: key), data["origin"] as? String == origin,
           let id = store.string(forKey: key + ".id"), UUID(uuidString: id) != nil,
           data["pairing"] as? String == id, let raw = data["mode"] as? String,
           let saved = Mode(rawValue: raw), let names = data["blocked"] as? [String],
           names.allSatisfy(Lookup.valid) {
            pairing = id; mode = saved; blocked = Set(names)
        } else {
            pairing = UUID().uuidString; mode = .never; blocked = []
            store.set(pairing, forKey: key + ".id")
            save()
        }
    }

    private func save() {
        store.set(["origin": origin, "pairing": pairing, "mode": mode.rawValue,
                   "blocked": blocked.sorted()] as [String: Any], forKey: key)
    }

    func forget() {
        connection(false); origin = ""; mode = .never; blocked = []
        store.removeObject(forKey: key); store.removeObject(forKey: key + ".id")
    }

    private func interrupt() {
        permit?.revoke(); permit = nil
        revision += 1; current = nil; prompt.dismiss()
    }

    private func invalidate() {
        interrupt()
        expiry?.cancel(); expiry = nil; grant = nil
    }

    func connection(_ connected: Bool) {
        invalidate(); online = connected && !origin.isEmpty
    }

    func cancel(_ id: String) {
        if current == id { interrupt() }
    }

    func select(_ value: Mode) { invalidate(); mode = value; save() }
    func setBlocked(_ name: String, _ deny: Bool) {
        guard Lookup.valid(name) else { return }
        invalidate()
        if deny { blocked.insert(name.lowercased()) } else { blocked.remove(name.lowercased()) }
        save()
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
                self?.invalidate()
            }
        }
    }

    func refreshLog() {
        do { events = try log.latest() }
        catch { events = []; logError = "Reading activity: \(error.localizedDescription)" }
    }

    func invoke(_ request: BridgeInvokeRequest) async -> BridgeInvokeResponse {
        let names = Lookup.validated(request)
        func reply(_ payload: String? = nil) -> BridgeInvokeResponse {
            let event = AccessLog.Event(time: Date(), allowed: payload != nil, count: names?.count ?? 0)
            do { try log.append(event); refreshLog() }
            catch { logError = "Saving activity: \(error.localizedDescription)" }
            return .init(id: request.id, ok: payload != nil, payloadJSON: payload)
        }
        guard online, current == nil, let names, !Task.isCancelled,
              names.allSatisfy({ !blocked.contains($0.lowercased()) }) else { return reply() }
        let budget = min(request.timeoutMs ?? 15000, 15000)
        guard budget > 500 else { return reply() }
        let deadline = now().advanced(by: .milliseconds(budget - 500))
        let stamp = revision
        current = request.id
        defer { if stamp == revision { current = nil; permit = nil } }
        func valid() -> Bool {
            stamp == revision && online && !Task.isCancelled && now() < deadline
        }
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
        guard let payload = await Lookup.resolve(names, permit: ticket, probe: probe, afterProbe: afterProbe),
              valid(), now() < cutoff else { return reply() }
        if extend { temporary(minutes: 15, names: Set(names)) }
        return reply(payload)
    }
}
