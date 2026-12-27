import Foundation
import Testing
@testable import HeadroomCore

final class FakePortal {
    let process = Process(), base: URL
    init(style: String) throws {
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [URL(fileURLWithPath: #filePath).deletingLastPathComponent().path + "/Fixtures/portal.py", style]
        process.standardOutput = pipe
        try process.run()
        let port = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        base = URL(string: "http://127.0.0.1:\(port)/")!
    }
    deinit { process.terminate() }
    var attempts: String { (try? String(contentsOf: base.appending(path: "attempts"), encoding: .utf8)) ?? "" }
    func portal(trusting hosts: Set<String> = ["127.0.0.1"]) -> Portal {
        var portal = Portal(trustedHosts: hosts)
        portal.probe = base.appending(path: "hotspot-detect.html")
        return portal
    }
}

@Suite struct PortalTests {
    @Test(arguments: ["redirect", "script", "meta"]) func signsIn(style: String) throws {
        let fake = try FakePortal(style: style), portal = fake.portal()
        #expect(portal.state() == .needsLogin)
        try portal.signIn(user: "26MCA0000", password: "p&ss w=rd+é")
        #expect(portal.state() == .online)
    }

    @Test func reportsAWrongPasswordAfterOneTry() throws {
        let fake = try FakePortal(style: "redirect")
        #expect(throws: Portal.Failure.refused) { try fake.portal().signIn(user: "26MCA0000", password: "wrong") }
        #expect(fake.attempts == "1")
    }

    @Test func neverSendsThePasswordToAnUnknownHost() throws {
        let fake = try FakePortal(style: "redirect")
        #expect(throws: Portal.Failure.unknownHost("127.0.0.1")) {
            try fake.portal(trusting: ["phc.prontonetworks.com"]).signIn(user: "26MCA0000", password: "p&ss w=rd+é")
        }
        #expect(fake.attempts == "0")
    }

    @Test func refusesATrustedPageThatPostsElsewhere() throws {
        let fake = try FakePortal(style: "elsewhere")
        #expect(throws: Portal.Failure.unknownHost("evil.example")) { try fake.portal().signIn(user: "26MCA0000", password: "p&ss w=rd+é") }
    }

    @Test func isOfflineWhenNothingAnswers() {
        var portal = Portal(trustedHosts: [])
        portal.probe = URL(string: "http://127.0.0.1:1/")!
        #expect(portal.state() == .offline)
    }

    @Test func ignoresPagesWithoutALogin() {
        let page = URL(string: "http://a.example/")!
        #expect(Portal.form(in: "", at: page) == nil)
        #expect(Portal.form(in: #"<form><input name="q"></form>"#, at: page) == nil)
        #expect(Portal.form(in: #"<form><input type="password" name="p"></form>"#, at: page) == nil)
    }
}
