import SwiftUI

struct FolderControls: View {
    @ObservedObject var gate: PermissionGate
    let path: String
    @State private var entry = ""
    @State private var error: String?
    @State private var proposed: FolderPolicy?
    @State private var original: FolderPolicy?
    @State private var question = ""
    @State private var root: SelectedFolder?

    private var policy: FolderPolicy { gate.folderPolicies[path] ?? FolderPolicy() }
    private var value: String { entry.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func apply(_ change: FolderPolicy) {
        do { try gate.setFolderPolicy(change, for: path); error = nil; entry = "" }
        catch { self.error = error.localizedDescription }
    }

    private func edit(confirm: String? = nil, _ update: (inout FolderPolicy) -> Void) {
        var next = policy
        update(&next)
        guard next != policy else { return }
        if let confirm {
            question = confirm; original = policy; proposed = next; root = gate.folders[path]
        } else { apply(next) }
    }

    var body: some View {
        Toggle("Include subfolders", isOn: Binding(get: { policy.recursive }, set: { enabled in
            edit(confirm: enabled ? "Extend the current rules to existing and future subfolders?" : nil) { $0.recursive = enabled }
        })).toggleStyle(.switch)
        Text(policy.recursive ? "Rules cover this folder and its subfolders." : "Rules cover files directly in this folder.").font(.caption)
        DisclosureGroup("Exclusions and exceptions") {
            protections
            customRules
        }
        .alert("Change shared access?", isPresented: Binding(get: { proposed != nil }, set: { _ in })) {
            Button("Cancel", role: .cancel) { proposed = nil; root = nil }
            Button("Confirm", role: .destructive) {
                defer { proposed = nil; root = nil }
                guard let proposed, let root, gate.folders[path] === root, original == policy else {
                    error = "Folder settings changed. Review them and try again."; return
                }
                apply(proposed)
            }
        } message: { Text(verbatim: "\(question)\n\(path)\nThe paired Gateway may gain access to sensitive files under your current rules.") }
        if let error { Text(error).font(.caption).foregroundStyle(.red) }
    }

    private var protections: some View {
        VStack(alignment: .leading) {
            Text("Block at every level").bold()
            ForEach(FolderPolicy.Protection.allCases, id: \.self) { item in
                Toggle(item.rawValue, isOn: Binding(get: { !policy.disabled.contains(item) }, set: { block in
                    edit(confirm: block ? nil : "Disable protection for \(item.rawValue)?") { rules in
                        if block { rules.disabled.remove(item) } else { rules.disabled.insert(item) }
                    }
                }))
            }
            Button("Restore defaults") { edit { $0.restoreDefaults() } }
            Text("Restores protections and clears file exceptions. Your custom blocks stay in place.").font(.caption)
        }
    }

    private var customRules: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Paths relative to this folder or a suffix like *.pem").font(.caption)
            TextField("de-learn/private or *.pem", text: $entry)
            HStack {
                Button("Exclude") { edit { $0.exclusions.insert(value) } }
                    .disabled(!FolderPolicy.validExclusion(value))
                Button("Except file…") {
                    edit(confirm: "Allow the exact file \(value) through matching name filters?") { $0.exceptions.insert(value) }
                }.disabled(!canExcept)
                Menu("Restrict…") {
                    ForEach(Capability.allCases.filter(\.isFile), id: \.self) { action in
                        Button("Block: \(action.title)") { edit { $0.restrictions[value, default: []].insert(action) } }
                    }
                }.disabled(FolderPolicy.components(value) == nil)
            }
            if !entry.isEmpty && !FolderPolicy.validExclusion(value) { Text("Use a relative path or *.extension.").font(.caption) }
            ForEach(policy.exclusions.sorted(), id: \.self) { name in
                row("Blocked: \(name)") { edit(confirm: "Remove the block for \(name)?") { $0.exclusions.remove(name) } }
            }
            ForEach(policy.exceptions.sorted(), id: \.self) { name in
                row("File exception: \(name)") { edit { $0.exceptions.remove(name) } }
            }
            ForEach(policy.restrictions.keys.sorted(), id: \.self) { name in
                ForEach(Capability.allCases.filter { policy.restrictions[name]?.contains($0) == true }, id: \.self) { action in
                    row("Blocked: \(action.title) · \(name)") {
                        edit(confirm: "Restore inherited \(action.title) for \(name)?") { rules in
                            rules.restrictions[name]?.remove(action)
                            if rules.restrictions[name]?.isEmpty == true { rules.restrictions[name] = nil }
                        }
                    }
                }
            }
        }
    }

    private var canExcept: Bool {
        var next = policy
        next.exceptions.insert(value)
        return Capability.allCases.filter(\.isFile).contains { action in
            !policy.permits(value, action: action) && next.permits(value, action: action)
        }
    }

    private func row(_ title: String, remove: @escaping () -> Void) -> some View {
        HStack { Text(verbatim: title).font(.caption); Spacer(); Button("Remove", action: remove) }
    }
}
