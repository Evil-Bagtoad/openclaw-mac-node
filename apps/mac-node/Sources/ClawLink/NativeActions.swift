import AppKit
import Darwin
import AVFoundation
import OpenClawKit
import ScreenCaptureKit
import UserNotifications

private final class PhotoReceiver: NSObject, AVCapturePhotoCaptureDelegate {
    let stream: AsyncStream<Data>.Continuation
    init(_ stream: AsyncStream<Data>.Continuation) { self.stream = stream }
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if error == nil, let data = photo.fileDataRepresentation() { stream.yield(data) }
        stream.finish()
    }
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor settings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if error != nil { stream.finish() }
    }
}

enum ActionCompletion: Error { case withheld }

@MainActor protocol ActionBackend {
    var hasStoppingCommand: Bool { get }
    var hasAdmittedFileOperation: Bool { get }
    func beginRevocation()
    func stop()
    func perform(_ action: LocalAction, folder: SelectedFolder?, deadline: ContinuousClock.Instant) async throws -> String
}

@MainActor final class NativeActions: ActionBackend {
    private let now: @Sendable () -> ContinuousClock.Instant
    private let beforeFileStep: @Sendable () -> Void
    private let afterFileStep: @Sendable () -> Void
    private var filePermit: FilePermit?
    private let didLaunch: @MainActor (Process) -> Void
    init(now: @escaping @Sendable () -> ContinuousClock.Instant, beforeFileStep: @escaping @Sendable () -> Void = {},
         afterFileStep: @escaping @Sendable () -> Void = {}, didLaunch: @escaping @MainActor (Process) -> Void = { _ in }) {
        self.afterFileStep = afterFileStep
        self.didLaunch = didLaunch
        self.now = now; self.beforeFileStep = beforeFileStep
    }
    private var generation = 0
    private var cleanup: (() -> Void)?
    private var stoppingCommand: Process?

    var hasStoppingCommand: Bool {
        if stoppingCommand?.isRunning == true { return true }
        stoppingCommand = nil
        return false
    }

    var hasAdmittedFileOperation: Bool { filePermit?.hasAdmittedOperation == true }
    func beginRevocation() { filePermit?.beginRevocation() }

    func stop() {
        beginRevocation()
        generation += 1
        cleanup?(); cleanup = nil
    }

    private func encode(_ fields: [String: String]) throws -> String {
        String(decoding: try JSONEncoder().encode(fields), as: UTF8.self)
    }

    private func image(_ image: CGImage) throws -> String {
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.7]),
              data.count < 700000 else { throw POSIXError(.EFBIG) }
        return try encode(["format": "jpg", "base64": data.base64EncodedString()])
    }

    func perform(_ action: LocalAction, folder: SelectedFolder?, deadline: ContinuousClock.Instant) async throws -> String {
        guard !hasStoppingCommand else { throw POSIXError(.EBUSY) }
        let stamp = generation
        func check(completed: Bool = false) throws {
            guard stamp == generation, now() < deadline, !Task.isCancelled else {
                if completed { throw ActionCompletion.withheld }
                throw CancellationError()
            }
        }
        let timeout = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            if self?.generation == stamp { self?.stop() }
        }
        defer { timeout.cancel(); if generation == stamp { stop() } }
        try check()
        switch action.scope.action {
        case .info:
            let system = ProcessInfo.processInfo
            return try encode(["macOS": system.operatingSystemVersionString, "processors": String(system.processorCount)])
        case .browse, .read, .write, .delete:
            guard let folder else { throw POSIXError(.EPERM) }
            let permit = FilePermit(until: deadline, now: now)
            filePermit = permit
            defer { if filePermit === permit { filePermit = nil } }
            return try await folder.perform(action, permit: permit, beforeStep: beforeFileStep, afterStep: afterFileStep)
        case .terminal:
            let process = Process(), pipe = Pipe()
            if let command = action.invocation {
                guard action.scope.command == command.key else { throw POSIXError(.EINVAL) }
                process.executableURL = URL(fileURLWithPath: command.executable, isDirectory: false)
                process.arguments = command.arguments
                process.currentDirectoryURL = URL(fileURLWithPath: command.directory, isDirectory: true)
            } else {
                guard let command = action.fields["command"], LocalAction.commands.contains(command) else { throw POSIXError(.EINVAL) }
                let words = command.components(separatedBy: " ")
                process.executableURL = URL(fileURLWithPath: words[0]); process.arguments = Array(words.dropFirst())
                process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
            }
            process.environment = ["LANG": "C"]; process.standardInput = FileHandle.nullDevice
            process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
            let reader = pipe.fileHandleForReading
            let fd = reader.fileDescriptor
            guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw POSIXError(.EIO) }
            var bytes = Data(), buffer = [UInt8](repeating: 0, count: 8192)
            func drain() throws {
                while true {
                    try check()
                    let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                    if count == 0 || (count < 0 && errno == EAGAIN) { return }
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw POSIXError(.EIO) }
                    guard bytes.count + count <= 65536 else { throw POSIXError(.EFBIG) }
                    bytes.append(contentsOf: buffer.prefix(count))
                }
            }
            try check()
            try process.run()
            cleanup = { [weak self] in
                if process.isRunning {
                    self?.stoppingCommand = process
                    process.terminate()
                }
                reader.closeFile()
            }
            didLaunch(process)
            while process.isRunning {
                try drain()
                do { try await Task.sleep(for: .milliseconds(25)) }
                catch {
                    if !process.isRunning && process.terminationStatus == 0 { throw ActionCompletion.withheld }
                    throw error
                }
            }
            try check(completed: process.terminationStatus == 0)
            guard process.terminationStatus == 0 else { throw POSIXError(.EIO) }
            try drain()
            return try encode(["stdout": String(decoding: bytes, as: UTF8.self)])
        case .clipboard:
            guard let text = NSPasteboard.general.string(forType: .string), text.utf8.count <= 65536 else { throw POSIXError(.EINVAL) }
            return try encode(["text": text])
        case .notify:
            let center = UNUserNotificationCenter.current()
            guard await center.notificationSettings().authorizationStatus == .authorized else { throw POSIXError(.EPERM) }
            try check()
            let content = UNMutableNotificationContent()
            content.title = "ClawLink: " + (action.fields["title"] ?? "")
            content.body = action.fields["body"] ?? ""
            try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
            return "{}"
        case .screen:
            guard CGPreflightScreenCaptureAccess() else { throw POSIXError(.EPERM) }
            try check()
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            try check()
            guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else { throw POSIXError(.ENODEV) }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.width = min(1280, display.width); config.height = config.width * display.height / max(1, display.width)
            let snapshot = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            try check(completed: true); return try image(snapshot)
        case .input:
            guard AXIsProcessTrusted(), NSWorkspace.shared.frontmostApplication?.processIdentifier != ProcessInfo.processInfo.processIdentifier else { throw POSIXError(.EPERM) }
            if let key = action.fields["key"], let code = LocalAction.keys[key] {
                guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
                      let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else { throw POSIXError(.EIO) }
                down.flags = []; up.flags = []
                down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
            } else {
                guard let x = Int(action.fields["x"] ?? ""), let y = Int(action.fields["y"] ?? "") else { throw POSIXError(.EINVAL) }
                let point = CGPoint(x: x, y: y)
                guard CGDisplayBounds(CGMainDisplayID()).contains(point), y > 40,
                      let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
                      let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) else { throw POSIXError(.EINVAL) }
                down.flags = []; up.flags = []
                down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
            }
            return "{}"
        case .microphone:
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { throw POSIXError(.EPERM) }
            try check()
            guard now() + .seconds(3) < deadline else { throw URLError(.timedOut) }
            let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".m4a")
            let recorder = try AVAudioRecorder(url: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 22050, AVNumberOfChannelsKey: 1])
            var finished = false
            cleanup = { finished = !recorder.isRecording; recorder.stop(); recorder.deleteRecording() }
            guard recorder.record(forDuration: 3) else { throw POSIXError(.EIO) }
            do { try await Task.sleep(for: .seconds(3)) }
            catch {
                if finished || (generation == stamp && !recorder.isRecording) { throw ActionCompletion.withheld }
                throw error
            }
            try check(completed: finished || (generation == stamp && !recorder.isRecording)); recorder.stop()
            let data = try Data(contentsOf: url)
            guard !data.isEmpty else { throw POSIXError(.EIO) }
            return try encode(["format": "m4a", "base64": data.base64EncodedString()])
        case .camera:
            guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { throw POSIXError(.EPERM) }
            try check()
            let camera = try CameraCapturePipelineSupport.preparePhotoSession(preferFrontCamera: true, deviceId: nil,
                pickCamera: { _, _ in
                    guard let device = AVCaptureDevice.default(for: .video) else { throw POSIXError(.ENODEV) }
                    return device
                }, mapSetupError: { _ in POSIXError(.EIO) })
            let (photos, sender) = AsyncStream<Data>.makeStream()
            let receiver = PhotoReceiver(sender)
            cleanup = { sender.finish(); camera.session.stopRunning() }
            camera.session.startRunning()
            try await CameraCapturePipelineSupport.warmUpCaptureSession()
            try check()
            camera.output.capturePhoto(with: CameraCapturePipelineSupport.makePhotoSettings(output: camera.output), delegate: receiver)
            defer { withExtendedLifetime(receiver) {} }
            for await data in photos {
                try check(completed: true)
                guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let photo = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceThumbnailMaxPixelSize: 1024] as CFDictionary) else { throw POSIXError(.EIO) }
                return try image(photo)
            }
            throw POSIXError(.EIO)
        }
    }
}
