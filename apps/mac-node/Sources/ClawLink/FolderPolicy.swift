import Foundation

struct FolderPolicy: Sendable, Equatable {
    enum Protection: String, CaseIterable, Sendable {
        case environment = ".env and .env.*"
        case git = ".git"
        case ssh = ".ssh"
        case keys = "Private keys and certificates"
        case credentials = "Credential files"

        static func matching(_ lower: String) -> Self? {
            if lower == ".env" || lower.hasPrefix(".env.") { return .environment }
            if lower == ".git" { return .git }
            if lower == ".ssh" { return .ssh }
            if [".pem", ".key", ".p12", ".pfx", ".ppk"].contains(where: { lower.hasSuffix($0) }) ||
                ["id_rsa", "id_dsa", "id_ecdsa", "id_ed25519"].contains(lower) { return .keys }
            if [".npmrc", ".netrc", ".pypirc", ".aws", ".git-credentials", "auth.json", "service-account.json"].contains(lower) ||
                ["credentials", "secrets", "tokens"].contains(where: { lower == $0 || lower.hasPrefix($0 + ".") }) { return .credentials }
            return nil
        }
    }

    var recursive = false
    var disabled: Set<Protection> = []
    var exclusions: Set<String> = []
    var exceptions: Set<String> = []
    var restrictions: [String: Set<Capability>] = [:]

    static func components(_ name: String, root: Bool = false) -> [String]? {
        if root && name.isEmpty { return [] }
        guard name.utf8.count <= 768 else { return nil }
        let parts = name.components(separatedBy: "/")
        guard parts.count <= 32, parts.allSatisfy({ part in
            part != "." && part != ".." && !part.hasPrefix(" ") && !part.hasSuffix(" ") &&
                part.wholeMatch(of: /[A-Za-z0-9_+. \-]{1,160}/) != nil
        }) else { return nil }
        return parts
    }

    static func validExclusion(_ value: String) -> Bool {
        if value.hasPrefix("*.") { return String(value.dropFirst(2)).wholeMatch(of: /[A-Za-z0-9_+.\-]{1,158}/) != nil }
        return components(value) != nil
    }

    mutating func restoreDefaults() {
        disabled.removeAll()
        exceptions.removeAll()
    }

    func permits(_ name: String, action: Capability, directory: Bool = false) -> Bool {
        guard action.isFile, let parts = Self.components(name, root: directory),
              recursive || parts.count <= (directory ? 0 : 1) else { return false }
        var relative = ""
        for (index, part) in parts.enumerated() {
            let lower = part.lowercased()
            relative = relative.isEmpty ? lower : relative + "/" + lower
            let isFile = !directory && index == parts.count - 1
            if lower.hasPrefix(".clawlink-") { return false }
            if restrictions.contains(where: { $0.key.lowercased() == relative && $0.value.contains(action) }) { return false }
            let exactException = isFile && exceptions.contains(name)
            if let protection = Protection.matching(lower) {
                if !disabled.contains(protection) && !exactException { return false }
            } else if lower.hasPrefix(".") { return false }
            for entry in exclusions {
                let rule = entry.lowercased()
                if rule == relative { return false }
                if rule.hasPrefix("*.") && lower.hasSuffix(String(rule.dropFirst())) && !exactException { return false }
            }
        }
        return true
    }
}
