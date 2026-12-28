import Foundation
import Synchronization
import OpenClawKit

struct Invitation: Decodable {
    let url: URL
    let bootstrapToken: String

    static func parse(_ text: String) -> URL? {
        guard let link = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              link.scheme == "https", link.host?.hasSuffix(".ts.net") == true,
              link.user == nil, link.password == nil, link.query == nil, link.fragment == nil,
              link.path.range(of: "^/j/[A-Za-z0-9_-]{22}$", options: .regularExpression) != nil else { return nil }
        return link
    }

    func matches(_ link: URL) -> Bool {
        url.scheme == "wss" && url.host == link.host && (url.port ?? 443) == (link.port ?? 443)
            && url.user == nil && url.password == nil && url.query == nil && url.fragment == nil
            && ["", "/"].contains(url.path) && !bootstrapToken.isEmpty
    }
}

final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}

final class LookupPermit: Sendable {
    private let active = NSLock()
    private let revoking = Atomic(false)
    private let deadline: ContinuousClock.Instant
    private let now: @Sendable () -> ContinuousClock.Instant
    init(until deadline: ContinuousClock.Instant, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.deadline = deadline; self.now = now
    }
    func beginRevocation() {
        revoking.store(true, ordering: .releasing)
    }
    var hasAdmittedProbe: Bool {
        guard active.try() else { return true }
        active.unlock()
        return false
    }
    func check(_ path: String, using probe: @Sendable (String) -> Bool) -> Bool? {
        // Never release the lock between permission check and filesystem access.
        active.withLock {
            guard !revoking.load(ordering: .acquiring), !Task.isCancelled, now() < deadline else { return nil }
            return probe(path)
        }
    }
}

enum Lookup {
    struct Query: Decodable { let bins: [String] }
    static func valid(_ name: String) -> Bool {
        name != "." && name != ".." && name.wholeMatch(of: /[A-Za-z0-9_+.\-]{1,100}/) != nil
    }

    static func validated(_ req: BridgeInvokeRequest) -> [String]? {
        guard req.command == "system.which", let raw = req.paramsJSON, raw.utf8.count <= 65536,
              let query = try? JSONDecoder().decode(Query.self, from: Data(raw.utf8)),
              (1...64).contains(query.bins.count), query.bins.allSatisfy(valid) else { return nil }
        return Set(query.bins).sorted()
    }

    @concurrent static func resolve(_ names: [String], permit: LookupPermit,
                                    probe: @Sendable (String) -> Bool,
                                    afterProbe: (@Sendable () async -> Void)? = nil) async -> String? {
        var bins = [String:String]()
        for bin in names {
            for base in ["/opt/homebrew/bin/", "/usr/local/bin/", "/usr/bin/", "/bin/"] {
                let path = base + bin
                guard let found = permit.check(path, using: probe) else { return nil }
                await afterProbe?()
                if found { bins[bin] = path; break }
            }
        }
        guard let data = try? JSONEncoder().encode(["bins": bins]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
