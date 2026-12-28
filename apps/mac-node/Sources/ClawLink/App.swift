import SwiftUI
import OpenClawKit

@main
struct ClawLinkApp: App {
    @StateObject private var model = NodeModel()
    var body: some Scene {
        MenuBarExtra("ClawLink", systemImage: model.online ? "link.circle.fill" : "link.circle") {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label("ClawLink", systemImage: "desktopcomputer").font(.headline)
                    Spacer()
                    Button { ClawLinkHelp.show() } label: {
                        Image(systemName: "questionmark.circle").font(.title3).frame(width: 26, height: 26)
                    }.buttonStyle(.plain).accessibilityLabel("ClawLink Help").help("ClawLink Help")
                }
                Text(model.status).foregroundStyle(model.online ? Color.green : Color.secondary)
                if let host = model.endpoint?.host { Text(host).font(.caption) }
                Divider()
                if model.endpoint == nil && !model.active {
                    SecureField("Private Tailscale join URL", text: $model.input)
                    if let link = Invitation.parse(model.input) {
                        Text("Connect to \(link.host ?? "") on port \(link.port ?? 443)").font(.caption)
                        Button("Pair and turn on") { model.start(link) }.buttonStyle(.borderedProminent)
                    } else if !model.input.isEmpty { Text("Paste a private https://…ts.net/j/… link.").font(.caption) }
                } else {
                    Toggle("Node access", isOn: Binding(get: { model.active }, set: { value in
                        if value { model.start(nil) } else { model.stop() }
                    })).toggleStyle(.switch)
                }
                if model.endpoint != nil {
                    CommandControls(gate: model.gate)
                    ScrollView { PermissionView(gate: model.gate) }.frame(height: 300)
                    Button("Revoke all permissions", role: .destructive) { model.gate.revokeAll() }
                }
                ActivityView(gate: model.gate)
                HStack {
                    if model.endpoint != nil { Button("Forget pairing") { model.forget() } }
                    Spacer()
                    Button("Quit") { NSApplication.shared.terminate(nil) }
                }
            }.frame(width: 338).padding(18)
        }.menuBarExtraStyle(.window)
    }
}

@MainActor final class NodeModel: ObservableObject {
    @Published var input = ""
    @Published var status = "Off"
    @Published var active = false
    @Published var online = false
    @Published var endpoint = UserDefaults.standard.url(forKey: "endpoint")
    private var connection: GatewayNodeSession?
    private var task: Task<Void, Never>?
    private var generation = 0
    private let prepared: Bool
    let gate = PermissionGate(log: .local)

    init() {
        let dir = URL.applicationSupportDirectory.appending(path: "ClawLink")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            prepared = DeviceIdentityStore.configureStateDirectory(dir)
        } catch { prepared = false }
        if let endpoint { gate.bind(endpoint) }
    }

    func stop() {
        gate.connection(false)
        generation += 1
        active = false; online = false; status = "Off"
        task?.cancel(); task = nil
        if let previous = connection { Task { await previous.disconnect() } }
        connection = nil
    }

    func forget() {
        gate.beginRevocation()
        UserDefaults.standard.removeObject(forKey: "endpoint")
        gate.forget()
        stop()
        if prepared, let url = endpoint, let id = DeviceIdentityStore.loadOrCreatePersisted(profile: .node) {
            DeviceAuthStore.clearToken(deviceId: id.deviceId, role: "node", gatewayID: url.absoluteString, profile: .node)
        }
        endpoint = nil; input = ""
        status = "Off. Remove the old device on the Gateway too."
    }

    func update(_ epoch: Int, connected: Bool) {
        guard generation == epoch, active else { return }
        gate.connection(connected)
        online = connected
        status = connected ? "Connected" : "Disconnected · Check Tailscale"
    }

    func start(_ link: URL?) {
        guard !active else { return }
        guard prepared, DeviceIdentityStore.loadOrCreatePersisted(profile: .node) != nil else {
            status = "Cannot open private app storage."; return
        }
        generation += 1
        let epoch = generation
        active = true; input = ""; status = "Connecting…"
        let session = GatewayNodeSession(trackAllInvokeCancellations: true)
        connection = session
        task = Task {
            do {
                var target = endpoint
                var bootstrap: String?
                if let link {
                    let client = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
                    defer { client.invalidateAndCancel() }
                    let (data, response) = try await client.data(for: URLRequest(url: link, timeoutInterval: 15))
                    guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 65536,
                          response.mimeType == "application/json" else { throw URLError(.badServerResponse) }
                    let invite = try JSONDecoder().decode(Invitation.self, from: data)
                    guard invite.matches(link) else { throw URLError(.badURL) }
                    target = invite.url; bootstrap = invite.bootstrapToken
                }
                guard let url = target, url.scheme == "wss", url.host?.hasSuffix(".ts.net") == true else { throw URLError(.badURL) }
                try Task.checkCancellation()
                if link != nil { gate.bind(url, fresh: true) }
                let options = GatewayConnectOptions(role: "node", scopes: [], scopesAreExplicit: true,
                    caps: ["system", "camera", "screen", "clawlink"],
                    commands: ["system.which", CommandRequest.route] + Capability.allCases.map(\.rawValue), permissions: [:], clientId: "openclaw-macos",
                    clientMode: "node", clientDisplayName: "ClawLink Mac", deviceIdentityProfile: .node,
                    allowStoredDeviceAuth: bootstrap == nil, deviceAuthGatewayID: url.absoluteString)
                try await session.connect(url: url, bootstrapToken: bootstrap, connectOptions: options, sessionBox: nil,
                    onConnected: { [weak self] in await self?.update(epoch, connected: true) },
                    onDisconnected: { [weak self] _ in await self?.update(epoch, connected: false) },
                    onInvoke: { [weak self] req in
                        guard let self else { return .init(id: req.id, ok: false) }
                        return await self.invoke(req, epoch: epoch)
                    }, onInvokeCancel: { [weak self] id in await self?.cancel(id, epoch: epoch) },
                    onRouteInvalidated: { [weak self] in await self?.update(epoch, connected: false) })
                guard generation == epoch else { await session.disconnect(); return }
                endpoint = url; UserDefaults.standard.set(url, forKey: "endpoint")
            } catch {
                guard generation == epoch else { await session.disconnect(); return }
                stop()
                status = link == nil ? "Offline. Check Tailscale or pair again." : "Pairing failed. Check Tailscale and use a fresh invite."
            }
        }
    }

    private func invoke(_ request: BridgeInvokeRequest, epoch: Int) async -> BridgeInvokeResponse {
        guard generation == epoch, active, online else { return .init(id: request.id, ok: false) }
        let response = await gate.invoke(request)
        guard generation == epoch, active, online, !Task.isCancelled else { return .init(id: request.id, ok: false) }
        return response
    }

    private func cancel(_ id: String, epoch: Int) {
        if generation == epoch { gate.cancel(id) }
    }
}
