import XCTest
import OpenClawKit
@testable import ClawLink

final class LinkTests: XCTestCase {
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
    func testLookupOnly() {
        XCTAssertFalse(Lookup.reply(.init(id: "1", command: "system.run")).ok)
        XCTAssertFalse(Lookup.reply(.init(id: "1", command: "system.which", paramsJSON: #"{"bins":["../test"]}"#)).ok)
        XCTAssertTrue(Lookup.reply(.init(id: "1", command: "system.which", paramsJSON: #"{"bins":["ls"]}"#)).ok)
    }
}
