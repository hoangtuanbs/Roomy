import XCTest
@testable import RoomyCore

/// Crash reports: reading MetricKit's payload, hiding the user name, keeping each report once, and the GitHub link
/// that carries nothing about the Mac.
final class CrashReportsTests: XCTestCase {
    private let home = "/Users/flowtester"
    private let date = Date(timeIntervalSince1970: 1_800_000_000)

    /// A payload in the shape `MXDiagnosticPayload.jsonRepresentation()` gives: one crash, one hang.
    private var payload: Data {
        Data("""
        {
          "timeStampBegin": "2026-12-22 10:00:00",
          "timeStampEnd": "2026-12-22 10:00:00",
          "crashDiagnostics": [{
            "version": "1.0.0",
            "diagnosticMetaData": {
              "appVersion": "0.2.0", "appBuildVersion": "130", "osVersion": "macOS 15.2 (24C101)",
              "platformArchitecture": "x86_64", "exceptionType": 1, "signal": 11, "exceptionCode": 0,
              "terminationReason": "Namespace SIGNAL, Code 11 Segmentation fault: 11",
              "virtualMemoryRegionInfo": "0 is not in any region. /Users/flowtester/Library/Caches/x"
            },
            "callStackTree": {
              "callStackPerThread": true,
              "callStacks": [
                {"threadAttributed": false, "callStackRootFrames": [{"binaryName": "libsystem_kernel.dylib", "offsetIntoBinaryTextSegment": 4096, "address": 1}]},
                {"threadAttributed": true, "callStackRootFrames": [{
                  "binaryName": "RoomyDisk", "offsetIntoBinaryTextSegment": 6699, "address": 4300000000, "sampleCount": 1,
                  "subFrames": [{"binaryName": "RoomyDisk", "offsetIntoBinaryTextSegment": 255, "address": 4300000001,
                    "subFrames": [{"binaryName": "libdyld.dylib", "offsetIntoBinaryTextSegment": 16, "address": 4300000002}]}]
                }]}
              ]
            }
          }],
          "hangDiagnostics": [{
            "diagnosticMetaData": {"appVersion": "0.2.0", "appBuildVersion": "0.2.0", "osVersion": "macOS 15.2 (24C101)", "hangDuration": "4 sec"},
            "callStackTree": {"callStacks": [{"callStackRootFrames": [{"binaryName": "AppKit", "address": 255}]}]}
          }]
        }
        """.utf8)
    }

    func testReadsTheCrashAndTheHang() throws {
        let reports = CrashReportParser.reports(fromPayload: payload, receivedAt: date, homePath: home)
        XCTAssertEqual(reports.map(\.kind), [.crash, .hang])
        let crash = reports[0]
        XCTAssertEqual(crash.summary, "Crash: EXC_BAD_ACCESS (SIGSEGV)")
        XCTAssertEqual(crash.appVersion, "0.2.0 (130)")
        XCTAssertEqual(crash.osVersion, "macOS 15.2 (24C101)")
        // The time is the payload's own, in the Mac's time zone.
        let parts = Calendar.current.dateComponents([.year, .month, .day, .hour], from: crash.receivedAt)
        XCTAssertEqual([parts.year, parts.month, parts.day, parts.hour], [2026, 12, 22, 10])
        // The thread macOS marked, innermost first.
        XCTAssertTrue(crash.text.contains("0  RoomyDisk + 0x1a2b\n1  RoomyDisk + 0xff\n2  libdyld.dylib + 0x10"), crash.text)
        XCTAssertFalse(crash.text.components(separatedBy: "Diagnostic from macOS:")[0].contains("libsystem_kernel"))
        XCTAssertTrue(crash.text.contains("Architecture: x86_64"))

        let hang = reports[1]
        XCTAssertEqual(hang.summary, "Hang: 4 sec")
        // A build equal to the version is not repeated.
        XCTAssertEqual(hang.appVersion, "0.2.0")
        XCTAssertTrue(hang.text.contains("0  AppKit 0xff"), hang.text)
    }

    func testTheUserNameNeverShows() {
        let reports = CrashReportParser.reports(fromPayload: payload, receivedAt: date, homePath: home)
        XCTAssertFalse(reports[0].text.contains("flowtester"), reports[0].text)
        XCTAssertTrue(reports[0].text.contains("~/Library/Caches/x"))
    }

    func testRedactsOtherUsersButKeepsSharedAndLongerNames() {
        let text = "/Users/flowtester/a /Users/flowtesterx/b \\/Users\\/someone\\/c /Users/Shared/d /Users/SharedStuff/e /Users/flowtester"
        XCTAssertEqual(CrashReportParser.redact(text, homePath: home + "/"),
                       "~/a /Users/<user>/b \\/Users\\/<user>\\/c /Users/Shared/d /Users/<user>/e ~")
        // A name with a space, and a differently cased home.
        XCTAssertEqual(CrashReportParser.redact("/Users/John Smith/x /users/FlowTester/y", homePath: home),
                       "/Users/<user>/x ~/y")
    }

    func testTheSameDiagnosticGetsTheSameID() {
        let first = CrashReportParser.reports(fromPayload: payload, receivedAt: date, homePath: home)
        let again = CrashReportParser.reports(fromPayload: payload, receivedAt: date.addingTimeInterval(60), homePath: home)
        XCTAssertEqual(first.map(\.id), again.map(\.id))
        XCTAssertNotEqual(first[0].id, first[1].id)
    }

    func testUnreadablePayloadsGiveNothing() {
        XCTAssertEqual(CrashReportParser.reports(fromPayload: Data("not json".utf8), receivedAt: date, homePath: home), [])
        XCTAssertEqual(CrashReportParser.reports(fromPayload: Data("{}".utf8), receivedAt: date, homePath: home), [])
        XCTAssertEqual(CrashReportParser.reports(fromPayload: Data(#"{"crashDiagnostics": [{}]}"#.utf8), receivedAt: date, homePath: home).first?.summary,
                       "Crash")
    }

    func testStoreKeepsEachReportOnceNewestFirst() throws {
        let store = CrashReportStore(directory: temporaryDirectory())
        let reports = CrashReportParser.reports(fromPayload: payload, receivedAt: date, homePath: home)
        XCTAssertEqual(try store.add(reports, now: date).count, 2)
        XCTAssertEqual(try store.add(reports, now: date).count, 0, "a payload handed over twice is kept once")
        let later = CrashReport(id: "abc", kind: .crash, receivedAt: date.addingTimeInterval(10), appVersion: "", osVersion: "",
                                summary: "Crash", text: "x")
        try store.add([later], now: date)
        XCTAssertEqual(store.load().first, later)
        XCTAssertEqual(store.load().count, 3)

        try store.delete(id: "abc")
        XCTAssertEqual(store.load().count, 2)
        try store.deleteAll()
        XCTAssertEqual(store.load(), [])
    }

    func testDeletedReportsDoNotComeBack() throws {
        let store = CrashReportStore(directory: temporaryDirectory())
        let reports = CrashReportParser.reports(fromPayload: payload, receivedAt: date, homePath: home)
        try store.add(reports, now: date)
        try store.deleteAll()
        XCTAssertEqual(try store.add(reports, now: date), [], "macOS handing the same payload over again brings nothing back")
        XCTAssertEqual(store.load(), [])
    }

    func testPayloadWithoutTimeUsesTheReadTime() {
        let reports = CrashReportParser.reports(fromPayload: Data(#"{"hangDiagnostics": [{}]}"#.utf8), receivedAt: date, homePath: home)
        XCTAssertEqual(reports.first?.receivedAt, date)
    }

    func testStoreDropsOldAndExtraReports() throws {
        let store = CrashReportStore(directory: temporaryDirectory(), limit: 3, maxAge: 100)
        let reports = (0..<5).map {
            CrashReport(id: "r\($0)", kind: .crash, receivedAt: date.addingTimeInterval(Double($0)), appVersion: "", osVersion: "",
                        summary: "Crash", text: "")
        }
        let added = try store.add(reports, now: date.addingTimeInterval(5))
        XCTAssertEqual(store.load().map(\.id), ["r4", "r3", "r2"])
        XCTAssertEqual(Set(added.map(\.id)), ["r4", "r3", "r2"], "only reports that stay are reported as new")
        try store.add([], now: date.addingTimeInterval(103))
        XCTAssertEqual(store.load().map(\.id), ["r4", "r3"], "reports older than the limit are dropped")
    }

    func testStoreFileNamesAreSafe() {
        let store = CrashReportStore(directory: URL(fileURLWithPath: "/tmp/x"))
        XCTAssertEqual(store.url(for: "../../etc/passwd").lastPathComponent, "etcpasswd.json")
        XCTAssertEqual(store.url(for: "/").lastPathComponent, "report.json")
    }

    func testIssueLinkCarriesOnlyTheTitleAndATemplate() throws {
        let report = CrashReportParser.reports(fromPayload: payload, receivedAt: date, homePath: home)[0]
        let url = try XCTUnwrap(CrashReportLink.newIssueURL(project: URL(string: "https://github.com/hoangtuanbs/Roomy")!, report: report))
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.path, "/hoangtuanbs/Roomy/issues/new")
        let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["title"], "Crash in RoomyDisk 0.2.0 (130) – Crash: EXC_BAD_ACCESS (SIGSEGV)")
        XCTAssertFalse(items["body"]?.contains("RoomyDisk + 0x") ?? true, "the report goes on the clipboard, not in the link")
        XCTAssertFalse(url.absoluteString.contains("macOS"))
    }

    private func temporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("CrashReportsTests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}
