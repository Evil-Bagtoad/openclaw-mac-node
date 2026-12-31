import XCTest
import Synchronization
import OpenClawKit
@testable import ClawLink

private final class Probes: Sendable {
    let clock = Mutex(ContinuousClock.now)
    let calls = Mutex(0)
    let finished = Mutex(false)
    var count: Int { calls.withLock { $0 } }
    func hit() -> Bool { calls.withLock { $0 += 1 }; return true }
}

@MainActor private final class FakePrompt: LookupPrompt {
    var answer = PermissionGate.Answer.deny
    var during: (() async -> Void)?
    var dismissed = false
    var calls = 0
    func ask(_ origin: String, _ names: [String], until deadline: ContinuousClock.Instant) async -> PermissionGate.Answer {
        calls += 1
        let action = during; during = nil
        await action?()
        return answer
    }
    func dismiss() { dismissed = true }
}

@MainActor private final class TestActions: ActionBackend {
    var hasStoppingCommand = false
    var hasAdmittedFileOperation = false
    var during: (() -> Void)?
    var suspend: (() async -> Void)?
    var withheld = false
    var fail = false
    var stops = 0
    var calls = 0
    func beginRevocation() {}
    func stop() { stops += 1 }
    func perform(_ action: LocalAction, folder: SelectedFolder?, deadline: ContinuousClock.Instant) async throws -> String {
        calls += 1
        let work = during; during = nil; work?()
        await suspend?()
        if withheld { throw ActionCompletion.withheld }
        if fail { throw POSIXError(.EIO) }
        return "{}"
    }
}

final class LinkTests: XCTestCase {
    func testRemainingTime() {
        XCTAssertEqual(remainingTime(.seconds(245)), "4m 05s remaining")
        XCTAssertEqual(remainingTime(.seconds(3600)), "60m 00s remaining")
        XCTAssertEqual(remainingTime(.milliseconds(59999)), "1m 00s remaining")
        XCTAssertEqual(remainingTime(.milliseconds(1)), "0m 01s remaining")
        XCTAssertEqual(remainingTime(.zero), "0m 00s remaining")
        XCTAssertEqual(remainingTime(.seconds(-1)), "0m 00s remaining")
    }

    private func makeLog() throws -> AccessLog {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return AccessLog(file: folder.appending(path: "access.txt"))
    }

    @MainActor func testFullHistoryAndPreview() async throws {
        let log = try makeLog()
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let gate = PermissionGate(log: log, store: store, probe: { _ in true })
        gate.bind(try XCTUnwrap(URL(string: "wss://test.ts.net")))
        gate.connection(true)
        let request = BridgeInvokeRequest(id: "1", command: "system.which", paramsJSON: #"{"bins":["private-name"]}"#)
        for _ in 0..<65 { _ = await gate.invoke(request) }
        gate.select(.always)
        _ = await gate.invoke(request)
        gate.forget()
        let reopened = PermissionGate(log: log, store: store)
        XCTAssertEqual(reopened.events.count, 10)
        XCTAssertEqual(reopened.events.map(\.allowed), [true] + Array(repeating: false, count: 9))
        let output = log.file.deletingLastPathComponent().appending(path: "export.txt")
        try await log.export(to: output)
        let text = try String(contentsOf: output, encoding: .utf8)
        XCTAssertEqual(text, try String(contentsOf: log.file, encoding: .utf8))
        XCTAssertEqual(text.split(separator: "\n").count, 66)
        XCTAssertTrue(text.hasSuffix("Executable lookup | Allowed: completed | Names: 1\n"))
        XCTAssertFalse(text.contains("private-name"))
        try FileManager.default.removeItem(at: log.file)
        reopened.refreshLog(); XCTAssertTrue(reopened.events.isEmpty)
        _ = await reopened.invoke(request)
        XCTAssertEqual(try log.latest().count, 1)
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), text)
    }

    func testOrigin() throws {
        let link = try XCTUnwrap(Invitation.parse("https://mac.example.ts.net:8443/j/abcdefghijklmnopqrstuv"))
        XCTAssertNil(Invitation.parse("https://mac.example.ts.net/j/test"))
        XCTAssertNil(Invitation.parse("http://mac.example.ts.net/j/test"))
        XCTAssertNil(Invitation.parse("https://mac.example.ts.net.evil.test/j/test"))
        for host in ["mac.example.ts.net:8443", "another.example.ts.net:8443", "mac.example.ts.net"] {
            let url = try XCTUnwrap(URL(string: "wss://" + host))
            XCTAssertEqual(Invitation(url: url, bootstrapToken: "fixture").matches(link), host == "mac.example.ts.net:8443")
        }
    }
    func testLookupOnly() async {
        XCTAssertNil(Lookup.validated(.init(id: "1", command: "system.run")))
        XCTAssertNil(Lookup.validated(.init(id: "1", command: "system.which", paramsJSON: #"{"bins":["../test"]}"#)))
        let permit = LookupPermit(until: .now.advanced(by: .seconds(5)), now: { .now })
        let result = await Lookup.resolve(["ls"], permit: permit, probe: { FileManager.default.isExecutableFile(atPath: $0) })
        XCTAssertTrue(result?.contains("ls") == true)
    }

    @MainActor func testLocalPolicy() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let url = try XCTUnwrap(URL(string: "wss://test.ts.net"))
        let request = BridgeInvokeRequest(id: "1", command: "system.which", paramsJSON: #"{"bins":["ls","git"]}"#)
        let spy = Probes()
        let gate = PermissionGate(log: try makeLog(), store: store, now: { spy.clock.withLock { $0 } }, probe: { _ in spy.hit() })
        gate.bind(url); gate.connection(true)
        func check(_ expected: Bool, line: UInt = #line) async {
            let before = spy.count
            let response = await gate.invoke(request)
            XCTAssertEqual(spy.count - before, expected ? 2 : 0, line: line)
            XCTAssertEqual(response.ok, expected, line: line)
            if !expected { XCTAssertNil(response.payloadJSON, line: line) }
        }
        await check(false)
        gate.temporary(minutes: 5); await check(true)
        spy.clock.withLock { $0 = $0.advanced(by: .seconds(300)) }; await check(false)
        gate.temporary(minutes: nil); gate.connection(false); gate.connection(true); await check(false)
        gate.select(.always); await check(true)
        gate.connection(false); await check(false); gate.connection(true)
        gate.setBlocked("Git", true); await check(false)
        gate.bind(url); gate.connection(true); await check(false)
        gate.setBlocked("git", false); await check(true)
        gate.bind(url, fresh: true); gate.connection(true); await check(false)
        gate.forget(); XCTAssertFalse(gate.events.isEmpty)
    }

    @MainActor func testRevocationDuringLookup() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let url = try XCTUnwrap(URL(string: "wss://test.ts.net"))
        let request = BridgeInvokeRequest(id: "1", command: "system.which", paramsJSON: #"{"bins":["git","ls"]}"#)
        for change in ["disable", "reenable", "disconnect", "block", "cancel", "task", "forget", "expire", "final", "all",
                       "overrideStop", "overrideDisable", "overrideExpire"] {
            let pauseAt = change == "final" ? 2 : 1
            let spy = Probes()
            let (started, signal) = AsyncStream<Void>.makeStream()
            let (release, resume) = AsyncStream<Void>.makeStream()
            let gate = PermissionGate(log: try makeLog(), store: store, now: { spy.clock.withLock { $0 } }, afterProbe: {
                if spy.count == pauseAt { signal.finish(); for await _ in release {} }
            }, probe: { _ in spy.hit() })
            gate.bind(url, fresh: true); gate.connection(true); gate.select(.always)
            if change.hasPrefix("override") {
                gate.select(.never)
                gate.allowAllCommands(minutes: 5, context: gate.commandContext)
            }
            if change == "expire" { gate.temporary(minutes: 5) }
            if change == "expire" || change == "overrideExpire" {
                spy.clock.withLock { $0 = $0.advanced(by: .seconds(299)) }
            }
            let task = Task {
                defer { signal.finish() }
                return await gate.invoke(request)
            }
            for await _ in started {}
            switch change {
            case "disable", "final", "overrideDisable": gate.select(.never)
            case "overrideStop": gate.endAllCommands()
            case "all": gate.revokeAll()
            case "reenable": gate.select(.never); gate.select(.always)
            case "disconnect": gate.connection(false); gate.connection(true)
            case "block": gate.setBlocked("ls", true)
            case "cancel": gate.cancel(request.id)
            case "task": task.cancel()
            case "forget": gate.forget()
            case "expire", "overrideExpire": spy.clock.withLock { $0 = $0.advanced(by: .seconds(1)) }
            default: XCTFail(change)
            }
            resume.finish()
            let result = await task.value
            XCTAssertEqual(spy.count, pauseAt, change)
            XCTAssertEqual(gate.events.first?.outcome, change == "final" ? .withheld : .cancelled)
            XCTAssertFalse(result.ok, change); XCTAssertNil(result.payloadJSON, change)
            if change.hasPrefix("override") {
                let retry = await gate.invoke(request)
                XCTAssertFalse(retry.ok, change); XCTAssertNil(gate.allCommandsUntil, change)
                XCTAssertEqual(gate.mode, .never, change); XCTAssertEqual(spy.count, pauseAt, change)
            }
            if change == "reenable" {
                let fresh = await gate.invoke(request)
                XCTAssertTrue(fresh.ok); XCTAssertEqual(spy.count, 3)
            }
        }
    }

    @MainActor func testLateLookupCannotClearReplacement() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let url = try XCTUnwrap(URL(string: "wss://test.ts.net"))
        for revokeReplacement in [false, true] {
            let spy = Probes()
            let (firstReady, firstSignal) = AsyncStream<Void>.makeStream()
            let (firstRelease, firstResume) = AsyncStream<Void>.makeStream()
            let (secondReady, secondSignal) = AsyncStream<Void>.makeStream()
            let (secondRelease, secondResume) = AsyncStream<Void>.makeStream()
            let gate = PermissionGate(log: try makeLog(), store: store, afterProbe: {
                switch spy.count {
                case 1: firstSignal.finish(); for await _ in firstRelease {}
                case 2: secondSignal.finish(); for await _ in secondRelease {}
                default: break
                }
            }, probe: { _ in spy.hit() })
            gate.bind(url, fresh: true); gate.connection(true); gate.select(.always)
            let raw = #"{"bins":["git","ls"]}"#
            let first = Task {
                defer { firstSignal.finish() }
                return await gate.invoke(.init(id: "old", command: "system.which", paramsJSON: raw))
            }
            for await _ in firstReady {}
            gate.select(.never); gate.select(.always)
            let second = Task {
                defer { secondSignal.finish() }
                return await gate.invoke(.init(id: "new", command: "system.which", paramsJSON: raw))
            }
            for await _ in secondReady {}
            firstResume.finish()
            let stale = await first.value
            XCTAssertFalse(stale.ok); XCTAssertNil(stale.payloadJSON)
            gate.cancel("old")
            let busy = await gate.invoke(.init(id: "other", command: "system.which", paramsJSON: raw))
            XCTAssertFalse(busy.ok); XCTAssertEqual(spy.count, 2)
            if revokeReplacement { gate.cancel("new") }
            secondResume.finish()
            let result = await second.value
            XCTAssertEqual(result.ok, !revokeReplacement)
            XCTAssertEqual(result.payloadJSON == nil, revokeReplacement)
            XCTAssertEqual(spy.count, revokeReplacement ? 2 : 3)
        }
    }

    @MainActor func testSuspendedApprovalAcrossRevocation() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let url = try XCTUnwrap(URL(string: "wss://test.ts.net"))
        let lookup = BridgeInvokeRequest(id: "lookup", command: "system.which", paramsJSON: #"{"bins":["ls"]}"#)
        let camera = BridgeInvokeRequest(id: "camera", command: Capability.camera.rawValue, paramsJSON: "{}")
        for request in [lookup, camera] {
            let isLookup = request.command == "system.which"
            for change in ["cancel", "all", "forget", "reconnect", "reenable", "deadline", "block"] {
                if !isLookup && change == "block" { continue }
                let spy = Probes(), prompt = FakePrompt(), backend = TestActions()
                let gate = PermissionGate(log: try makeLog(), store: store, now: { spy.clock.withLock { $0 } },
                    prompt: prompt, native: backend, probe: { _ in spy.hit() })
                gate.bind(url, fresh: true); gate.connection(true); gate.select(.ask)
                let scope = Scope(action: .camera)
                gate.configure(scope, .ask)
                let (started, signal) = AsyncStream<Void>.makeStream()
                let (release, resume) = AsyncStream<Void>.makeStream()
                prompt.dismissed = false
                prompt.answer = isLookup ? .quarterHour : .once
                prompt.during = { signal.finish(); for await _ in release {} }
                let work = Task { defer { signal.finish() }; return await gate.invoke(request) }
                for await _ in started {}
                XCTAssertEqual(prompt.calls, 1, change)
                switch change {
                case "cancel": gate.cancel(request.id)
                case "all": gate.revokeAll()
                case "forget": gate.forget()
                case "reconnect": gate.connection(false); gate.connection(true)
                case "reenable":
                    if isLookup { gate.select(.never); gate.select(.ask) }
                    else { gate.configure(scope, .never); gate.configure(scope, .ask) }
                case "deadline": spy.clock.withLock { $0 = $0.advanced(by: .seconds(15)) }
                case "block": gate.setBlocked("ls", true)
                default: XCTFail(change)
                }
                if change != "deadline" { XCTAssertTrue(prompt.dismissed, change) }
                resume.finish()
                let stale = await work.value
                XCTAssertFalse(stale.ok, change); XCTAssertNil(stale.payloadJSON, change)
                XCTAssertEqual(spy.count, 0, change); XCTAssertEqual(backend.calls, 0, change)
                XCTAssertNil(gate.grant, change)
                if change == "reconnect" || change == "reenable" {
                    prompt.answer = .once
                    let fresh = await gate.invoke(request)
                    XCTAssertTrue(fresh.ok, change); XCTAssertEqual(prompt.calls, 2, change)
                    XCTAssertEqual(spy.count + backend.calls, 1, change)
                }
            }
        }
    }

    @MainActor func testBlockedProbeAndMisses() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let spy = Probes()
        let (started, signal) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let gate = PermissionGate(log: try makeLog(), store: store, probe: { _ in
            _ = spy.hit()
            if spy.count == 1 {
                signal.finish()
                if release.wait(timeout: .now() + 3) == .timedOut { XCTFail("Probe release timed out") }
                spy.finished.withLock { $0 = true }
            }
            return false
        })
        gate.bind(try XCTUnwrap(URL(string: "wss://test.ts.net"))); gate.connection(true); gate.select(.always)
        let request = BridgeInvokeRequest(id: "1", command: "system.which", paramsJSON: #"{"bins":["ls"]}"#)
        let work = Task { defer { signal.finish() }; return await gate.invoke(request) }
        for await _ in started {}
        gate.select(.never)
        XCTAssertFalse(spy.finished.withLock { $0 })
        XCTAssertNotNil(gate.drainingRevision)
        XCTAssertEqual(store.dictionary(forKey: "ClawLink.lookup.v1")?["mode"] as? String, "Never")
        gate.select(.always)
        let busy = await gate.invoke(request)
        XCTAssertFalse(busy.ok); XCTAssertEqual(spy.count, 1)
        release.signal()
        let result = await work.value
        XCTAssertTrue(spy.finished.withLock { $0 }); XCTAssertNil(gate.drainingRevision)
        XCTAssertNil(result.payloadJSON); XCTAssertFalse(result.ok); XCTAssertEqual(spy.count, 1)
        gate.select(.always)
        let miss = await gate.invoke(request)
        XCTAssertTrue(miss.ok); XCTAssertEqual(spy.count, 5)
    }

    @MainActor func testDeliveryPermitAfterGateReturn() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let spy = Probes()
        let gate = PermissionGate(log: try makeLog(), store: store, now: { spy.clock.withLock { $0 } },
                                  native: TestActions(), probe: { _ in spy.hit() })
        gate.bind(try XCTUnwrap(URL(string: "wss://test.ts.net"))); gate.connection(true)
        let info = Scope(action: .info)
        gate.configure(info, .always); gate.select(.always)
        let native = await gate.invoke(.init(id: "info", command: info.action.rawValue, paramsJSON: "{}"))
        let independent = try XCTUnwrap(native.deliveryAllowed)
        for change in ["disable", "cancel", "block", "expiry", "disconnect"] {
            let result = await gate.invoke(.init(id: change, command: "system.which", paramsJSON: #"{"bins":["ls"]}"#))
            let check = try XCTUnwrap(result.deliveryAllowed)
            XCTAssertTrue(check())
            switch change {
            case "disable": gate.select(.never); gate.select(.always)
            case "cancel": gate.cancel(change)
            case "block": gate.setBlocked("ls", true); gate.setBlocked("ls", false)
            case "expiry": spy.clock.withLock { $0 += .seconds(15) }
            default: gate.connection(false); gate.connection(true)
            }
            XCTAssertFalse(check(), change)
            if change == "disable" || change == "cancel" || change == "block" { XCTAssertTrue(independent()) }
        }
    }

    @MainActor func testExpiryDuringActivityWrite() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        for lookup in [true, false] {
            let spy = Probes(), backend = TestActions()
            let gate = PermissionGate(log: try makeLog(), store: store, now: { spy.clock.withLock { $0 } },
                                      native: backend, afterActivity: { spy.clock.withLock { $0 += .seconds(1) } },
                                      probe: { _ in spy.hit() })
            gate.bind(try XCTUnwrap(URL(string: "wss://test.ts.net")), fresh: true); gate.connection(true)
            let info = Scope(action: .info)
            if lookup { gate.temporary(minutes: 5) } else { gate.allowTemporarily(info, minutes: 5) }
            spy.clock.withLock { $0 += .seconds(299) }
            let response = await gate.invoke(.init(id: "late", command: lookup ? "system.which" : info.action.rawValue,
                                                   paramsJSON: lookup ? #"{"bins":["ls"]}"# : "{}"))
            XCTAssertFalse(response.ok); XCTAssertNil(response.payloadJSON)
            XCTAssertEqual(gate.events.first?.outcome, .completed)
            XCTAssertEqual(gate.events.count, 1)
            XCTAssertEqual(lookup ? spy.count : backend.calls, 1)
        }
    }

    @MainActor func testNativeScopeAndAudit() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let actions = TestActions(), prompt = FakePrompt(), spy = Probes()
        let gate = PermissionGate(log: try makeLog(), store: store, now: { spy.clock.withLock { $0 } }, prompt: prompt, native: actions)
        gate.bind(try XCTUnwrap(URL(string: "wss://test.ts.net"))); gate.connection(true)
        prompt.answer = .once
        for feature in [Capability.camera, .microphone, .clipboard, .screen, .input, .notify] {
            let scope = Scope(action: feature)
            let fields = feature == .input ? ["key": "up"] : (feature == .notify ? ["title": "Title", "body": "Body"] : [:])
            let request = BridgeInvokeRequest(id: "native", command: feature.rawValue, paramsJSON: String(decoding: try JSONEncoder().encode(fields), as: UTF8.self))
            gate.configure(scope, .ask)
            prompt.during = { gate.configure(Scope(action: .info), .never) }
            actions.during = { gate.select(.never) }
            let result = await gate.invoke(request)
            XCTAssertTrue(result.ok); XCTAssertEqual(gate.events.first?.outcome, .completed)
            actions.fail = true
            let failed = await gate.invoke(request)
            XCTAssertFalse(failed.ok); XCTAssertEqual(gate.events.first?.outcome, .failed)
            actions.fail = false
            let before = actions.stops
            actions.during = { gate.configure(scope, .never) }
            let late = await gate.invoke(request)
            XCTAssertNil(late.payloadJSON); XCTAssertEqual(actions.stops, before + 1)
            XCTAssertEqual(gate.events.first?.outcome, .withheld)
            let calls = actions.calls
            _ = await gate.invoke(request)
            XCTAssertEqual(actions.calls, calls); XCTAssertEqual(gate.events.first?.outcome, .denied)
        }
        let info = Scope(action: .info)
        let request = BridgeInvokeRequest(id: "native", command: info.action.rawValue, paramsJSON: "{}")
        let changes: [() -> Void] = [{ gate.cancel("native") }, { gate.revokeAll() }, { gate.connection(false) },
            { spy.clock.withLock { $0 = $0.advanced(by: .seconds(1)) } }]
        for change in changes {
            gate.connection(true); gate.allowTemporarily(info, minutes: 5)
            spy.clock.withLock { $0 = $0.advanced(by: .seconds(299)) }
            actions.during = change
            let result = await gate.invoke(request)
            XCTAssertFalse(result.ok); XCTAssertNil(result.payloadJSON); XCTAssertEqual(gate.events.first?.outcome, .withheld)
        }
        let folder = gate.log.file.deletingLastPathComponent()
        try gate.addFolder(folder)
        let path = try XCTUnwrap(gate.folders.keys.first)
        gate.configure(Scope(action: .read, folder: path), .always)
        actions.during = { gate.removeFolder(path) }
        let params = try JSONEncoder().encode(["folder": path, "name": "sample.txt"])
        let read = await gate.invoke(.init(id: "read", command: Capability.read.rawValue, paramsJSON: String(decoding: params, as: UTF8.self)))
        XCTAssertFalse(read.ok); XCTAssertNil(read.payloadJSON); XCTAssertEqual(gate.events.first?.outcome, .withheld)
    }

    @MainActor func testApprovalScopeAndLateAnswers() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let spy = Probes(), prompt = FakePrompt()
        let gate = PermissionGate(log: try makeLog(), store: store, prompt: prompt, probe: { _ in spy.hit() })
        gate.bind(try XCTUnwrap(URL(string: "wss://test.ts.net")))
        let request = BridgeInvokeRequest(id: "1", command: "system.which", paramsJSON: #"{"bins":["ls"]}"#)
        let other = BridgeInvokeRequest(id: "2", command: "system.which", paramsJSON: #"{"bins":["git"]}"#)
        prompt.answer = .quarterHour
        let actions: [() -> Void] = [{ gate.select(.never) }, { gate.connection(false) }, { gate.cancel("1") }]
        for action in actions {
            gate.connection(true); gate.select(.ask); prompt.dismissed = false
            prompt.during = {
                let concurrent = await gate.invoke(other)
                XCTAssertFalse(concurrent.ok)
                action()
            }
            let late = await gate.invoke(request)
            XCTAssertTrue(prompt.dismissed); XCTAssertFalse(late.ok); XCTAssertNil(late.payloadJSON)
            XCTAssertNil(gate.grant); XCTAssertEqual(spy.count, 0)
        }
        prompt.answer = .once
        let once = await gate.invoke(request)
        XCTAssertTrue(once.ok); XCTAssertNil(gate.grant)
        prompt.answer = .quarterHour
        let grant = await gate.invoke(request)
        XCTAssertTrue(grant.ok); XCTAssertEqual(prompt.calls, 5)
        prompt.answer = .deny
        let repeatLookup = await gate.invoke(request)
        XCTAssertTrue(repeatLookup.ok); XCTAssertEqual(prompt.calls, 5)
        let unrelated = await gate.invoke(other)
        XCTAssertFalse(unrelated.ok); XCTAssertEqual(prompt.calls, 6); XCTAssertEqual(spy.count, 3)
    }

    @MainActor func testIndependentExpiryAndCancellation() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let spy = Probes(), prompt = FakePrompt(), backend = TestActions()
        let gate = PermissionGate(log: try makeLog(), store: store, now: { spy.clock.withLock { $0 } }, prompt: prompt, native: backend, probe: { _ in spy.hit() })
        let url = try XCTUnwrap(URL(string: "wss://test.ts.net"))
        gate.bind(url); gate.connection(true)
        gate.temporary(minutes: 15, names: ["ls"])
        spy.clock.withLock { $0 = $0.advanced(by: .seconds(899)) }
        prompt.answer = .once
        prompt.during = {
            spy.clock.withLock { $0 = $0.advanced(by: .seconds(1)) }
            gate.expireLookupGrant()
        }
        let other = await gate.invoke(.init(id: "other", command: "system.which", paramsJSON: #"{"bins":["git"]}"#))
        XCTAssertTrue(other.ok); XCTAssertNil(gate.grant); XCTAssertEqual(spy.count, 1)
        prompt.answer = .deny
        let expired = await gate.invoke(.init(id: "old", command: "system.which", paramsJSON: #"{"bins":["ls"]}"#))
        XCTAssertFalse(expired.ok); XCTAssertEqual(spy.count, 1)
        let info = Scope(action: .info)
        gate.configure(info, .always); gate.bind(url); gate.connection(true)
        XCTAssertEqual(gate.rules[info], .always)
        let request = BridgeInvokeRequest(id: "info", command: info.action.rawValue, paramsJSON: "{}")
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (release, resume) = AsyncStream<Void>.makeStream()
        backend.suspend = { signal.finish(); for await _ in release {} }
        let work = Task { defer { signal.finish() }; return await gate.invoke(request) }
        for await _ in started {}
        gate.configure(info, .never); resume.finish()
        let result = await work.value
        XCTAssertNil(result.payloadJSON); XCTAssertEqual(gate.events.first?.outcome, .withheld)
        backend.suspend = nil; backend.withheld = true; gate.configure(info, .always)
        let withheld = await gate.invoke(request)
        XCTAssertFalse(withheld.ok); XCTAssertEqual(gate.events.first?.outcome, .withheld)
        backend.withheld = false; backend.fail = true
        _ = await gate.invoke(request); XCTAssertNotNil(gate.actionError)
        backend.fail = false
        _ = await gate.invoke(request); XCTAssertNil(gate.actionError)
    }

    @MainActor func testFileDeadlineBeforeCommit() async throws {
        let folder = try SelectedFolder(makeLog().file.deletingLastPathComponent())
        let file = URL(fileURLWithPath: folder.path).appending(path: "sample.txt")
        try "original".write(to: file, atomically: true, encoding: .utf8)
        for capability in [Capability.write, .delete, .read] {
            var fields = ["folder": folder.path, "name": "sample.txt"]
            if capability == .write { fields["text"] = "replacement" }
            let params = String(decoding: try JSONEncoder().encode(fields), as: UTF8.self)
            let action = try XCTUnwrap(LocalAction(.init(id: "test", command: capability.rawValue, paramsJSON: params)))
            for cutoff in 1...5 {
                for revoke in [true, false] {
                    let spy = Probes()
                    let end = spy.clock.withLock { $0 + .seconds(10) }
                    let permit = FilePermit(until: end, now: { spy.clock.withLock { $0 } })
                    let (started, signal) = AsyncStream<Void>.makeStream()
                    let release = DispatchSemaphore(value: 0)
                    let work = Task {
                        defer { signal.finish() }
                        return try await folder.perform(action, permit: permit) {
                            _ = spy.hit()
                            if spy.count == cutoff {
                                signal.finish()
                                if release.wait(timeout: .now() + 3) == .timedOut { XCTFail("File worker blocked the main actor") }
                            }
                        }
                    }
                    for await _ in started {}
                    if revoke { permit.beginRevocation() } else { spy.clock.withLock { $0 = end } }
                    release.signal()
                    do { _ = try await work.value; XCTFail("Operation continued after cutoff") }
                    catch is CancellationError {}
                    XCTAssertEqual(spy.count, cutoff)
                    XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original")
                    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["sample.txt"])
                }
            }
        }
    }

    @MainActor func testNativeFileRevocation() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let log = try makeLog()
        let directory = log.file.deletingLastPathComponent().appending(path: "Selected")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let file = directory.appending(path: "sample.txt")
        try "original".write(to: file, atomically: true, encoding: .utf8)
        let url = try XCTUnwrap(URL(string: "wss://test.ts.net"))
        for capability in [Capability.read, .write, .delete, .browse] {
            for cutoff in 1...5 {
                for change in ["disable", "all", "remove", "disconnect", "forget", "policy"] {
                    let spy = Probes(), prompt = FakePrompt()
                    let (started, signal) = AsyncStream<Void>.makeStream()
                    let release = DispatchSemaphore(value: 0)
                    let backend = NativeActions(now: { .now }, beforeFileStep: {
                        _ = spy.hit()
                        if spy.count == cutoff {
                            signal.finish()
                            if release.wait(timeout: .now() + 3) == .timedOut { XCTFail("File worker stalled") }
                        }
                    })
                    let gate = PermissionGate(log: log, store: store, prompt: prompt, native: backend)
                    gate.bind(url, fresh: true); gate.connection(true); try gate.addFolder(directory)
                    let path = try XCTUnwrap(gate.folders.keys.first)
                    let scope = Scope(action: capability, folder: path)
                    gate.configure(scope, .ask); prompt.answer = .once
                    var fields = ["folder": path, "name": capability == .browse ? "" : "sample.txt"]
                    if capability == .write { fields["text"] = "replacement" }
                    let params = String(decoding: try JSONEncoder().encode(fields), as: UTF8.self)
                    let work = Task {
                        defer { signal.finish() }
                        return await gate.invoke(.init(id: "file", command: capability.rawValue, paramsJSON: params))
                    }
                    for await _ in started {}
                    switch change {
                    case "disable": gate.configure(scope, .never)
                    case "all": gate.revokeAll()
                    case "remove": gate.removeFolder(path)
                    case "policy":
                        var policy = FolderPolicy(); policy.exclusions.insert("sample.txt")
                        try gate.setFolderPolicy(policy, for: path)
                    case "disconnect": gate.connection(false)
                    case "forget": gate.forget()
                    default: XCTFail(change)
                    }
                    release.signal()
                    let response = await work.value
                    XCTAssertFalse(response.ok); XCTAssertNil(response.payloadJSON)
                    XCTAssertEqual(gate.events.first?.outcome, .cancelled)
                    XCTAssertEqual(spy.count, cutoff)
                    XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original")
                    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: path), ["sample.txt"])
                }
            }
        }
    }

    func testFolderFilters() {
        var p = FolderPolicy()
        XCTAssertTrue(p.permits("README.md", action: .read))
        XCTAssertFalse(p.permits("src/main.py", action: .read))
        XCTAssertFalse(p.permits("src", action: .browse, directory: true))
        p.recursive = true
        XCTAssertTrue(p.permits("src/main.py", action: .read))
        for path in ["/etc", "src/..", "./src", "src//a", "src/", "src/.env", "src/.ENV.dev", "x/.git/config",
                     ".ssh/file", "a/id_rsa", "nested/key.PEM", "src/credentials.json", "x/.other", "../outside"] {
            for action in Capability.allCases.filter(\.isFile) { XCTAssertFalse(p.permits(path, action: action), path) }
        }
        p.exclusions = ["src/private", "*.txt"]
        p.exceptions = ["src/.env.example", "src/private/key.pem", "src/Public.txt"]
        XCTAssertTrue(p.permits("src/.env.example", action: .read))
        XCTAssertFalse(p.permits("src/.env.example", action: .browse, directory: true))
        XCTAssertFalse(p.permits("src/private/key.pem", action: .read))
        XCTAssertFalse(p.permits("src/PRIVATE/a", action: .write))
        XCTAssertTrue(p.permits("src/Public.txt", action: .read))
        XCTAssertFalse(p.permits("src/Other.txt", action: .read))
        p.restrictions["src"] = [.delete]
        XCTAssertFalse(p.permits("src/main.py", action: .delete))
        XCTAssertTrue(p.permits("src/main.py", action: .read))
        p.disabled.insert(.environment)
        XCTAssertTrue(p.permits("src/.env.local", action: .read))
        p.restoreDefaults()
        XCTAssertFalse(p.permits("src/.env.example", action: .read))
        XCTAssertFalse(p.permits("src/Public.txt", action: .read))
        XCTAssertFalse(p.permits("src/main.py", action: .delete))
    }

    @MainActor func testNestedFolderSharing() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let log = try makeLog(), prompt = FakePrompt()
        let gate = PermissionGate(log: log, store: store, prompt: prompt)
        gate.bind(try XCTUnwrap(URL(string: "wss://test.ts.net"))); gate.connection(true)
        let root = log.file.deletingLastPathComponent().appending(path: "Projects")
        let child = root.appending(path: "de-learn/src")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try gate.addFolder(root)
        let path = try XCTUnwrap(gate.folders.keys.first)
        func request(_ action: Capability, _ name: String) async throws -> BridgeInvokeResponse {
            var fields = ["folder": path, "name": name]
            if action == .write { fields["text"] = "sample" }
            let raw = String(decoding: try JSONEncoder().encode(fields), as: UTF8.self)
            return await gate.invoke(.init(id: UUID().uuidString, command: action.rawValue, paramsJSON: raw))
        }
        let name = "de-learn/src/main.py"
        prompt.answer = .once
        for action in [Capability.write, .delete] { gate.configure(Scope(action: action, folder: path), .ask) }
        let denied = try await request(.write, name)
        XCTAssertFalse(denied.ok); XCTAssertEqual(prompt.calls, 0)
        var rules = FolderPolicy(); rules.recursive = true
        try gate.setFolderPolicy(rules, for: path)
        XCTAssertThrowsError(try gate.addFolder(child))
        let written = try await request(.write, name)
        XCTAssertTrue(written.ok)
        let script = child.appending(path: "main.py")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let replaced = try await request(.write, name)
        XCTAssertTrue(replaced.ok); XCTAssertTrue(FileManager.default.isExecutableFile(atPath: script.path))
        let noBrowse = try await request(.browse, "de-learn/src")
        XCTAssertFalse(noBrowse.ok)
        gate.configure(Scope(action: .browse, folder: path), .always)
        let rootListing = try await request(.browse, "")
        XCTAssertTrue(rootListing.payloadJSON?.contains("de-learn") == true)
        try "fixture".write(to: child.appending(path: ".env"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: child.appending(path: "link"), withDestinationURL: root)
        let listed = try await request(.browse, "de-learn/src")
        let data = Data(try XCTUnwrap(listed.payloadJSON).utf8)
        XCTAssertEqual(try JSONDecoder().decode([String: [[String: String]]].self, from: data), ["entries": [["type":"file", "name":"main.py"]]])
        let noRead = try await request(.read, name); XCTAssertFalse(noRead.ok)
        gate.allowTemporarily(Scope(action: .read, folder: path), minutes: nil)
        let allowed = try await request(.read, name)
        let delivery = try XCTUnwrap(allowed.deliveryAllowed); XCTAssertTrue(delivery())
        let link = try await request(.read, "de-learn/src/link/" + name); XCTAssertFalse(link.ok)
        rules.exclusions.insert("de-learn/src")
        try gate.setFolderPolicy(rules, for: path); XCTAssertFalse(delivery())
        let excluded = try await request(.read, name); XCTAssertFalse(excluded.ok)
        rules.exclusions.removeAll(); try gate.setFolderPolicy(rules, for: path)
        prompt.during = { gate.removeFolder(path) }
        let deleted = try await request(.delete, name)
        XCTAssertFalse(deleted.ok); XCTAssertTrue(FileManager.default.fileExists(atPath: child.appending(path: "main.py").path))
        XCTAssertTrue(gate.folderPolicies.isEmpty)
    }

    @MainActor func testRevocationInsideFinalFileStep() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let log = try makeLog()
        let directory = log.file.deletingLastPathComponent().appending(path: "Admitted")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let file = directory.appending(path: "sample.txt")
        for capability in [Capability.read, .write, .delete] {
            try "original".write(to: file, atomically: true, encoding: .utf8)
            let spy = Probes(), prompt = FakePrompt()
            let (started, signal) = AsyncStream<Void>.makeStream()
            let release = DispatchSemaphore(value: 0)
            let backend = NativeActions(now: { .now }, afterFileStep: {
                _ = spy.hit()
                if spy.count == 5 {
                    signal.finish()
                    if release.wait(timeout: .now() + 5) == .timedOut { XCTFail("File drain blocked the menu") }
                }
            })
            let gate = PermissionGate(log: log, store: store, prompt: prompt, native: backend)
            gate.bind(try XCTUnwrap(URL(string: "wss://test.ts.net")), fresh: true)
            gate.connection(true); try gate.addFolder(directory)
            let path = try XCTUnwrap(gate.folders.keys.first)
            let scope = Scope(action: capability, folder: path)
            gate.configure(scope, .ask); prompt.answer = .once
            var fields = ["folder": path, "name": "sample.txt"]
            if capability == .write { fields["text"] = "replacement" }
            let params = String(decoding: try JSONEncoder().encode(fields), as: UTF8.self)
            let work = Task {
                defer { signal.finish() }
                return await gate.invoke(.init(id: "old", command: capability.rawValue, paramsJSON: params))
            }
            for await _ in started {}
            gate.configure(scope, .never); gate.configure(scope, .ask)
            XCTAssertNotNil(gate.drainingRevision)
            gate.select(.always)
            let lookup = BridgeInvokeRequest(id: "next", command: "system.which", paramsJSON: #"{"bins":["ls"]}"#)
            let busy = await gate.invoke(lookup)
            XCTAssertFalse(busy.ok)
            release.signal()
            let result = await work.value
            XCTAssertFalse(result.ok); XCTAssertNil(result.payloadJSON)
            XCTAssertEqual(gate.events.first?.outcome, .withheld)
            XCTAssertNil(gate.drainingRevision); XCTAssertEqual(spy.count, 5)
            if capability == .delete {
                XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            } else {
                XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), capability == .write ? "replacement" : "original")
            }
            let recovered = await gate.invoke(lookup)
            XCTAssertTrue(recovered.ok)
        }
    }

    @MainActor func testPendingAuthenticationAndLookupGrant() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let spy = Probes(), prompt = FakePrompt()
        let gate = PermissionGate(log: try makeLog(), store: store, prompt: prompt, probe: { _ in spy.hit() })
        gate.bind(try XCTUnwrap(URL(string: "wss://test.ts.net"))); gate.connection(true)
        let lookup = BridgeInvokeRequest(id: "lookup", command: "system.which", paramsJSON: #"{"bins":["ls"]}"#)
        gate.select(.always)
        let pending = gate.commandContext
        gate.select(.never)
        gate.allowAllCommands(minutes: 5, context: pending)
        let denied = await gate.invoke(lookup)
        XCTAssertFalse(denied.ok); XCTAssertNil(gate.allCommandsUntil); XCTAssertEqual(spy.count, 0)
        gate.select(.ask); prompt.answer = .quarterHour
        prompt.during = { gate.allowAllCommands(minutes: 5, context: gate.commandContext) }
        let allowed = await gate.invoke(lookup)
        XCTAssertTrue(allowed.ok); XCTAssertNotNil(gate.allCommandsUntil)
        gate.endAllCommands(); prompt.answer = .deny
        let covered = await gate.invoke(lookup)
        XCTAssertTrue(covered.ok); XCTAssertEqual(prompt.calls, 1)
        gate.connection(false)
    }

    @MainActor func testCommandDrainAcrossReconnect() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let backend = TestActions(), prompt = FakePrompt(), spy = Probes()
        let gate = PermissionGate(log: try makeLog(), store: store, prompt: prompt, native: backend, probe: { _ in spy.hit() })
        gate.bind(try XCTUnwrap(URL(string: "wss://test.ts.net"))); gate.connection(true)
        gate.select(.always); gate.setNewCommandPrompts(true); prompt.answer = .once
        backend.during = { [weak backend, weak gate] in
            backend?.hasStoppingCommand = true
            gate?.cancel("stop")
        }
        let raw = #"{"executable":"/bin/sleep","arguments":["8"],"directory":"/"}"#
        let stopped = await gate.invoke(.init(id: "stop", command: CommandRequest.route, paramsJSON: raw))
        XCTAssertFalse(stopped.ok); XCTAssertNil(stopped.payloadJSON); XCTAssertTrue(gate.stoppingCommand)
        gate.connection(false); gate.connection(true)
        let lookup = BridgeInvokeRequest(id: "next", command: "system.which", paramsJSON: #"{"bins":["ls"]}"#)
        let busy = await gate.invoke(lookup)
        XCTAssertFalse(busy.ok); XCTAssertEqual(spy.count, 0)
        backend.hasStoppingCommand = false
        let limit = ContinuousClock.now + .seconds(3)
        while gate.stoppingCommand && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(20)) }
        let recovered = await gate.invoke(lookup)
        XCTAssertTrue(recovered.ok); XCTAssertEqual(spy.count, 1)
    }

    @MainActor func testNativeCommandCancellationAndDeadline() async throws {
        let raw = #"{"executable":"/bin/sleep","arguments":["8"],"directory":"/"}"#
        let action = try XCTUnwrap(LocalAction(.init(id: "sleep", command: CommandRequest.route, paramsJSON: raw)))
        for reason in ["stop", "cancel", "deadline"] {
            var child: Process?
            let (ready, signal) = AsyncStream<Void>.makeStream()
            let backend = NativeActions(now: { .now }, didLaunch: { child = $0; signal.finish() })
            let task = Task { @MainActor in
                defer { signal.finish() }
                let budget: Duration = reason == "deadline" ? .seconds(2) : .seconds(4)
                return try await backend.perform(action, folder: nil, deadline: .now + budget)
            }
            for await _ in ready {}
            if reason == "stop" { backend.stop() }
            if reason == "cancel" { task.cancel() }
            do {
                _ = try await task.value
                XCTFail("Cancelled command returned output: \(reason)")
            } catch is CancellationError {}
            let process = try XCTUnwrap(child, reason)
            let limit = ContinuousClock.now + .seconds(2)
            while process.isRunning && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertFalse(process.isRunning, reason)
            XCTAssertFalse(backend.hasStoppingCommand, reason)
            if !process.isRunning { XCTAssertEqual(process.terminationReason, .uncaughtSignal, reason) }
        }
    }

    @MainActor func testNativeCommandOutputAndExit() async throws {
        let backend = NativeActions(now: { .now })
        func run(_ executable: String, _ arguments: [String]) async throws -> String {
            let fields: [String: Any] = ["executable": executable, "arguments": arguments, "directory": "/"]
            let raw = String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
            let action = try XCTUnwrap(LocalAction(.init(id: "output", command: CommandRequest.route, paramsJSON: raw)))
            return try await backend.perform(action, folder: nil, deadline: .now + .seconds(5))
        }
        let result = try await run("/usr/bin/printf", ["%65536s", "x"])
        let data = try JSONDecoder().decode([String: String].self, from: Data(result.utf8))
        XCTAssertEqual(data["stdout"], String(repeating: " ", count: 65535) + "x")
        do {
            _ = try await run("/usr/bin/printf", ["%65537s", "x"])
            XCTFail("Over-limit output was accepted")
        } catch let error as POSIXError { XCTAssertEqual(error.code, .EFBIG) }
        do {
            _ = try await run("/usr/bin/false", [])
            XCTFail("Nonzero exit was accepted")
        } catch let error as POSIXError { XCTAssertEqual(error.code, .EIO) }
    }

    @MainActor func testRuntimeCommandDecisions() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let backend = TestActions(), prompt = FakePrompt(), spy = Probes()
        let gate = PermissionGate(log: try makeLog(), store: store, now: { spy.clock.withLock { $0 } },
                                  prompt: prompt, native: backend, probe: { _ in spy.hit() })
        let url = try XCTUnwrap(URL(string: "wss://test.ts.net"))
        let first = #"{"executable":"/usr/bin/printf","arguments":["a b"],"directory":"/"}"#
        let second = #"{"executable":"/usr/bin/printf","arguments":["a","b"],"directory":"/"}"#
        let third = #"{"executable":"/usr/bin/printf","arguments":["a b"],"directory":"/tmp"}"#
        let scope = Scope(action: .terminal, command: try XCTUnwrap(CommandRequest(json: first)).key)
        func verify(_ raw: String, _ expected: Bool, line: UInt = #line) async {
            let count = backend.calls
            let result = await gate.invoke(.init(id: "dynamic", command: CommandRequest.route, paramsJSON: raw))
            XCTAssertEqual(result.ok, expected, line: line)
            XCTAssertEqual(backend.calls, count + (expected ? 1 : 0), line: line)
            if !expected { XCTAssertNil(result.payloadJSON, line: line) }
        }
        gate.bind(url); gate.connection(true)
        await verify(first, false); XCTAssertEqual(prompt.calls, 0)
        gate.setNewCommandPrompts(true)
        prompt.answer = .once
        let held = await gate.invoke(.init(id: "held", command: CommandRequest.route, paramsJSON: first))
        let canDeliver = try XCTUnwrap(held.deliveryAllowed)
        XCTAssertTrue(held.ok); XCTAssertTrue(canDeliver()); XCTAssertNil(gate.rules[scope])
        prompt.answer = .block; await verify(first, false)
        XCTAssertFalse(canDeliver())
        prompt.answer = .always; await verify(second, true)
        gate.bind(url); gate.connection(true)
        await verify(first, false); await verify(second, true); XCTAssertEqual(prompt.calls, 3)
        backend.during = { gate.setNewCommandPrompts(false) }
        await verify(second, true)
        XCTAssertFalse(gate.askForNewCommands)
        gate.setNewCommandPrompts(true)
        prompt.during = { gate.setNewCommandPrompts(false) }
        await verify(third, false)
        XCTAssertEqual(prompt.calls, 4)
        gate.setNewCommandPrompts(true)
        prompt.answer = .once
        let beforeOnce = backend.calls
        backend.during = { gate.setNewCommandPrompts(false) }
        let revoked = await gate.invoke(.init(id: "once", command: CommandRequest.route, paramsJSON: third))
        XCTAssertEqual(backend.calls, beforeOnce + 1)
        XCTAssertFalse(revoked.ok); XCTAssertNil(revoked.payloadJSON)
        XCTAssertEqual(gate.events.first?.outcome, .withheld)
        await verify(third, false)
        gate.setNewCommandPrompts(true)
        prompt.answer = .session; await verify(third, true); await verify(third, true)
        XCTAssertEqual(prompt.calls, 6)
        let old = gate.commandContext
        gate.connection(false); gate.connection(true)
        gate.allowAllCommands(minutes: 5, context: old); XCTAssertNil(gate.allCommandsUntil)
        prompt.answer = .deny; await verify(third, false)
        gate.setBlocked("ls", true)
        let lookup = BridgeInvokeRequest(id: "ls", command: "system.which", paramsJSON: #"{"bins":["ls"]}"#)
        gate.allowAllCommands(minutes: 5, context: gate.commandContext)
        await verify(first, true)
        let found = await gate.invoke(lookup); XCTAssertTrue(found.ok)
        let info = await gate.invoke(.init(id: "info", command: Capability.info.rawValue, paramsJSON: "{}"))
        XCTAssertFalse(info.ok)
        await verify(#"{"executable":"relative","arguments":[],"directory":"/"}"#, false)
        spy.clock.withLock { $0 += .seconds(300) }
        await verify(first, false); XCTAssertNil(gate.allCommandsUntil)
        let blocked = await gate.invoke(lookup); XCTAssertFalse(blocked.ok)
        await verify(second, true)
        gate.allowAllCommands(minutes: 30, context: gate.commandContext)
        backend.during = { gate.endAllCommands() }
        let interrupted = await gate.invoke(.init(id: "stop", command: CommandRequest.route, paramsJSON: first))
        XCTAssertFalse(interrupted.ok); XCTAssertNil(interrupted.payloadJSON); XCTAssertNil(gate.allCommandsUntil)
        await verify(first, false)
        gate.allowAllCommands(minutes: 60, context: gate.commandContext)
        gate.connection(false); gate.connection(true); await verify(first, false)
        gate.removeCommand(scope); prompt.answer = .always
        prompt.during = { gate.cancel("dynamic") }; await verify(first, false); XCTAssertNil(gate.rules[scope])
        prompt.answer = .quarterHour; await verify(first, true)
        XCTAssertNotNil(gate.temporaryRules[scope])
        gate.allowAllCommands(minutes: 5, context: gate.commandContext)
        backend.during = { gate.endAllCommands() }
        await verify(first, true)
        XCTAssertNil(gate.allCommandsUntil)
        XCTAssertNotNil(gate.temporaryRules[scope])
        gate.allowAllCommands(minutes: 5, context: gate.commandContext)
        backend.during = { gate.endAllCommands() }
        await verify(second, true)
        let expiry = try XCTUnwrap(gate.temporaryRules[scope]?.end)
        spy.clock.withLock { $0 = expiry }
        let previousCalls = prompt.calls
        prompt.during = { XCTAssertNil(gate.temporaryRules[scope]) }
        prompt.answer = .once; await verify(first, true)
        XCTAssertEqual(prompt.calls, previousCalls + 1)
        XCTAssertEqual(gate.rules[scope], .ask)
        prompt.answer = .deny; await verify(first, false)
        gate.revokeAll(); gate.bind(url); gate.connection(true)
        await verify(first, false); await verify(second, false)
        XCTAssertFalse(gate.askForNewCommands); XCTAssertNil(gate.allCommandsUntil)
    }

    @MainActor func testExactCommandRules() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let backend = TestActions(), prompt = FakePrompt()
        let gate = PermissionGate(log: try makeLog(), store: store, prompt: prompt, native: backend)
        let url = try XCTUnwrap(URL(string: "wss://test.ts.net"))
        let uptime = Scope(action: .terminal, command: "/usr/bin/uptime")
        let machine = Scope(action: .terminal, command: "/usr/bin/uname -m")
        func check(_ command: String, _ allowed: Bool, line: UInt = #line) async throws {
            let data = try JSONEncoder().encode(["command": command])
            let calls = backend.calls
            let result = await gate.invoke(.init(id: UUID().uuidString, command: Capability.terminal.rawValue,
                                                 paramsJSON: String(decoding: data, as: UTF8.self)))
            XCTAssertEqual(result.ok, allowed, line: line)
            XCTAssertEqual(backend.calls, calls + (allowed ? 1 : 0), line: line)
            if !allowed { XCTAssertNil(result.payloadJSON, line: line) }
        }
        gate.bind(url); gate.connection(true); gate.select(.always)
        try await check("/usr/bin/uptime", false)
        gate.configure(uptime, .always); gate.configure(machine, .ask)
        gate.bind(url); gate.connection(true); gate.select(.never)
        try await check("/usr/bin/uptime", true)
        for other in ["/usr/bin/sw_vers", "/usr/bin/uptime -p", "uptime", "/usr/bin/uname", "/usr/bin/uname -a"] {
            try await check(other, false)
        }
        XCTAssertEqual(prompt.calls, 0)
        prompt.answer = .once
        prompt.during = { gate.configure(uptime, .never) }
        try await check("/usr/bin/uname -m", true)
        prompt.during = { gate.configure(machine, .never) }
        try await check("/usr/bin/uname -m", false)
        XCTAssertEqual(prompt.calls, 2)
        gate.allowTemporarily(uptime, minutes: nil)
        try await check("/usr/bin/uptime", true)
        gate.connection(false); gate.connection(true)
        try await check("/usr/bin/uptime", false)
        gate.configure(machine, .always); gate.revokeAll(); gate.bind(url); gate.connection(true)
        try await check("/usr/bin/uname -m", false)
    }

    @MainActor func testFeatureIsolation() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let prompt = FakePrompt(), log = try makeLog()
        let gate = PermissionGate(log: log, store: store, prompt: prompt)
        gate.bind(try XCTUnwrap(URL(string: "wss://test.ts.net")))
        gate.connection(true)
        func verify(_ action: Capability, _ fields: [String: String], _ expected: Bool, line: UInt = #line) async throws {
            let params = String(decoding: try JSONEncoder().encode(fields), as: UTF8.self)
            let result = await gate.invoke(.init(id: UUID().uuidString, command: action.rawValue, paramsJSON: params))
            XCTAssertEqual(result.ok, expected, line: line)
            if !expected { XCTAssertNil(result.payloadJSON, line: line) }
        }
        let denied = TestActions()
        let defaults = PermissionGate(log: log, store: store, prompt: prompt, native: denied)
        defaults.bind(try XCTUnwrap(URL(string: "wss://test.ts.net"))); defaults.connection(true)
        try defaults.addFolder(log.file.deletingLastPathComponent())
        let selected = try XCTUnwrap(defaults.folders.keys.first)
        for action in Capability.allCases {
            var fields = [String: String]()
            switch action {
            case .browse, .read, .write, .delete:
                fields = ["folder": selected, "name": "sample.txt"]
                if action == .write { fields["text"] = "sample" }
            case .terminal: fields = ["command": "/usr/bin/uptime"]
            case .input: fields = ["key": "up"]
            case .notify: fields = ["title": "Test", "body": "Sample"]
            default: break
            }
            let params = String(decoding: try JSONEncoder().encode(fields), as: UTF8.self)
            let request = BridgeInvokeRequest(id: "default", command: action.rawValue, paramsJSON: params)
            XCTAssertNotNil(LocalAction(request))
            let response = await defaults.invoke(request)
            XCTAssertFalse(response.ok); XCTAssertNil(response.payloadJSON)
            XCTAssertEqual(denied.calls, 0); XCTAssertEqual(prompt.calls, 0)
        }
        gate.allowTemporarily(Scope(action: .info), minutes: nil)
        try await verify(.info, [:], true)
        gate.connection(false); gate.connection(true)
        try await verify(.info, [:], false)
        gate.configure(Scope(action: .terminal, command: "/usr/bin/uname -m"), .ask)
        try await verify(.terminal, ["command": "/bin/sh"], false)
        XCTAssertEqual(prompt.calls, 0)
        prompt.answer = .once
        try await verify(.terminal, ["command": "/usr/bin/uname -m"], true)
        let backend = TestActions()
        let isolated = PermissionGate(log: log, store: store, prompt: prompt, native: backend)
        isolated.bind(try XCTUnwrap(URL(string: "wss://test.ts.net"))); isolated.connection(true)
        isolated.configure(Scope(action: .input), .ask)
        isolated.configure(Scope(action: .microphone), .ask)
        let previous = prompt.calls
        _ = await isolated.invoke(.init(id: "click", command: Capability.input.rawValue, paramsJSON: #"{"x":"100","y":"40"}"#))
        _ = await isolated.invoke(.init(id: "short", command: Capability.microphone.rawValue, paramsJSON: "{}", timeoutMs: 3500))
        XCTAssertEqual(prompt.calls, previous)
        for action in [Capability.camera, .microphone, .screen, .clipboard, .input, .notify] {
            let scope = Scope(action: action)
            isolated.configure(scope, .ask)
            let before = prompt.calls
            prompt.during = { isolated.configure(scope, .never) }
            let fields = action == .input ? ["key": "up"] : (action == .notify ? ["title": "Hello", "body": "World"] : [:])
            let params = String(decoding: try JSONEncoder().encode(fields), as: UTF8.self)
            let response = await isolated.invoke(.init(id: "revoked", command: action.rawValue, paramsJSON: params))
            XCTAssertFalse(response.ok); XCTAssertNil(response.payloadJSON); XCTAssertEqual(backend.calls, 0)
            XCTAssertEqual(prompt.calls, before + 1)
        }
        let directory = log.file.deletingLastPathComponent().appending(path: "Selected")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try gate.addFolder(directory)
        let path = try XCTUnwrap(gate.folders.keys.first)
        let file = directory.appending(path: "sample.txt")
        let params = ["folder": path, "name": "sample.txt"]
        gate.configure(Scope(action: .write, folder: path), .ask)
        try await verify(.write, ["folder": path, "name": "sample.txt", "text": "example"], true)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "example")
        try await verify(.read, params, false)
        gate.configure(Scope(action: .read, folder: path), .always)
        try await verify(.read, params, true)
        try await verify(.read, ["folder": path, "name": "../access.txt"], false)
        try FileManager.default.createSymbolicLink(at: directory.appending(path: "alias"), withDestinationURL: log.file)
        try await verify(.read, ["folder": path, "name": "alias"], false)
        try await verify(.delete, params, false)
        gate.configure(Scope(action: .delete, folder: path), .ask)
        try await verify(.delete, params, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        gate.revokeAll()
        XCTAssertTrue(gate.folders.isEmpty); XCTAssertTrue(gate.rules.isEmpty)
        try await verify(.terminal, ["command": "/usr/bin/uname -m"], false)
    }
}
