import Foundation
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

enum Lookup {
    struct Query: Decodable { let bins: [String] }
    static func reply(_ req: BridgeInvokeRequest) -> BridgeInvokeResponse {
        guard req.command == "system.which", let raw = req.paramsJSON,
              let query = try? JSONDecoder().decode(Query.self, from: Data(raw.utf8)),
              (1...64).contains(query.bins.count) else { return .init(id: req.id, ok: false) }
        var bins = [String:String]()
        for bin in query.bins {
            guard bin.range(of: "^[A-Za-z0-9_+.-]{1,100}$", options: .regularExpression) != nil,
                  bin != ".", bin != ".." else { return .init(id: req.id, ok: false) }
            for base in ["/opt/homebrew/bin/", "/usr/local/bin/", "/usr/bin/", "/bin/"] {
                let path = base + bin
                if FileManager.default.isExecutableFile(atPath: path) { bins[bin] = path; break }
            }
        }
        guard let data = try? JSONEncoder().encode(["bins": bins]) else { return .init(id: req.id, ok: false) }
        return .init(id: req.id, ok: true, payloadJSON: String(decoding: data, as: UTF8.self))
    }
}
