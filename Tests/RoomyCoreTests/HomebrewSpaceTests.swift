import Foundation
import XCTest
@testable import RoomyCore

/// Homebrew cache cleanup through a fake `brew`, plus a check that Command passes environment values through.
final class HomebrewSpaceTests: XCTestCase {
    private let brew = "/opt/homebrew/bin/brew"

    private let dryRunOutput = """
        Would remove: /Users/tester/Library/Caches/Homebrew/wget--1.24.5.tar.gz (1 file, 4.6MB)
        Would remove: /Users/tester/Library/Caches/Homebrew/downloads/abc--node-22.tar.gz (3 files, 1.2GB)
        Would remove: /Users/tester/Library/Caches/Homebrew/api (14 files, 2.3KB)
        ==> This operation would free approximately 1.2GB of disk space.

        """

    func testNotInstalledRunsNothing() {
        let runner = FakeToolRunner()
        let cleanup = HomebrewCleanup(runner: runner, exists: { _ in false })
        XCTAssertEqual(cleanup.preview(), .notInstalled)
        XCTAssertEqual(cleanup.run(), .notInstalled)
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testFindsIntelBrewWhenAppleSiliconPathIsMissing() {
        let runner = FakeToolRunner(replies: ["brew cleanup --prune=all --dry-run": FakeToolRunner.reply(dryRunOutput)])
        let cleanup = HomebrewCleanup(runner: runner, exists: { $0 == "/usr/local/bin/brew" })
        guard case .ready = cleanup.preview() else { return XCTFail("expected ready") }
        XCTAssertEqual(runner.calls.first?.executable, "/usr/local/bin/brew")
    }

    func testPreviewParsesItemsAndTotal() throws {
        let runner = FakeToolRunner(replies: ["brew cleanup --prune=all --dry-run": FakeToolRunner.reply(dryRunOutput)])
        guard case .ready(let preview) = HomebrewCleanup(runner: runner, exists: { $0 == self.brew }).preview() else {
            return XCTFail("expected ready")
        }
        XCTAssertEqual(preview.items.map(\.path), [
            "/Users/tester/Library/Caches/Homebrew/downloads/abc--node-22.tar.gz",
            "/Users/tester/Library/Caches/Homebrew/wget--1.24.5.tar.gz",
            "/Users/tester/Library/Caches/Homebrew/api",
        ], "largest first")
        let big = try XCTUnwrap(preview.items.first)
        XCTAssertEqual(big.bytes, 1_288_490_189, "1.2GB is 1024-based for Homebrew")
        XCTAssertEqual(big.files, 3)
        XCTAssertEqual(preview.items.last?.bytes, 2_355)
        XCTAssertEqual(preview.totalBytes, 1_288_490_189, "the summary line wins")
    }

    func testPreviewTotalFallsBackToSumWithoutSummary() {
        let text = """
            Would remove: /a/one (1 file, 1KB)
            Would remove: /a/two (2 files, 2KB)

            """
        let preview = HomebrewCleanup.parsePreview(text)
        XCTAssertEqual(preview.totalBytes, 3_072)
        XCTAssertEqual(preview.items.count, 2)
    }

    func testPathsWithParenthesesKeepTheirName() {
        let preview = HomebrewCleanup.parsePreview("Would remove: /a/Foo (beta) (2 files, 1KB)\n")
        XCTAssertEqual(preview.items.first?.path, "/a/Foo (beta)")
        XCTAssertEqual(preview.items.first?.bytes, 1_024)
    }

    func testPreviewSendsQuietEnvironment() {
        let runner = FakeToolRunner(replies: ["brew cleanup --prune=all --dry-run": FakeToolRunner.reply(dryRunOutput)])
        _ = HomebrewCleanup(runner: runner, exists: { $0 == self.brew }).preview()
        let environment = runner.calls.first?.environment
        XCTAssertEqual(environment?["HOMEBREW_NO_AUTO_UPDATE"], "1")
        XCTAssertEqual(environment?["HOMEBREW_NO_ANALYTICS"], "1")
        XCTAssertEqual(environment?["HOMEBREW_NO_INSTALL_CLEANUP"], "1")
    }

    func testPreviewFailureIsReported() {
        let runner = FakeToolRunner(replies: ["brew cleanup --prune=all --dry-run": FakeToolRunner.reply("Error", status: 1)])
        XCTAssertEqual(HomebrewCleanup(runner: runner, exists: { $0 == self.brew }).preview(), .failed)
    }

    func testRunReturnsFreedBytes() {
        let output = """
            ==> Removing: /Users/tester/Library/Caches/Homebrew/wget--1.24.5.tar.gz... (4.6MB)
            ==> This operation has freed approximately 512.0MB of disk space.

            """
        let runner = FakeToolRunner(replies: ["brew cleanup --prune=all": FakeToolRunner.reply(output)])
        let cleanup = HomebrewCleanup(runner: runner, exists: { $0 == self.brew })
        XCTAssertEqual(cleanup.run(), .ready(536_870_912))
        XCTAssertEqual(runner.calls.first?.arguments, ["cleanup", "--prune=all"])
        XCTAssertEqual(runner.calls.first?.environment?["HOMEBREW_NO_ANALYTICS"], "1")
    }

    func testRunFailureIsReported() {
        let runner = FakeToolRunner()
        XCTAssertEqual(HomebrewCleanup(runner: runner, exists: { $0 == self.brew }).run(), .failed)
    }

    func testCommandPassesEnvironmentThrough() throws {
        let output = try XCTUnwrap(Command.run("/usr/bin/env", [], timeout: 10,
                                               environment: ["ROOMY_TEST_VALUE": "42"]))
        XCTAssertEqual(output.status, 0)
        XCTAssertTrue(output.text.contains("ROOMY_TEST_VALUE=42"))
        XCTAssertTrue(output.text.contains("PATH="), "the app's own environment is kept")
    }

    func testCommandWithoutEnvironmentIsUnchanged() throws {
        let output = try XCTUnwrap(Command.run("/usr/bin/env", [], timeout: 10))
        XCTAssertFalse(output.text.contains("ROOMY_TEST_VALUE"))
    }

    /// Lines as a real `brew cleanup --prune=all --dry-run` printed them on macOS 26 (Homebrew 5).
    func testParsesRealDryRunOutput() throws {
        let text = """
            Would remove: /Users/me/Library/Caches/Homebrew/openssl@3--3.6.4 (11MB)
            Would remove: /Users/me/Library/Caches/Homebrew/ca-certificates--2026-08-13 (112.2KB)
            Would remove: /opt/homebrew/Library/Homebrew/vendor/portable-ruby/4.0.5_1 (1,707 files, 34.6MB)
            ==> This operation would free approximately 392MB of disk space.
            """
        let preview = HomebrewCleanup.parsePreview(text)
        XCTAssertEqual(preview.items.count, 3)
        let ruby = try XCTUnwrap(preview.items.first { $0.path.hasSuffix("4.0.5_1") })
        XCTAssertEqual(ruby.files, 1707)
        XCTAssertEqual(Double(ruby.bytes), 34.6 * 1024 * 1024, accuracy: 2)
        XCTAssertEqual(preview.totalBytes, 392 * 1024 * 1024)
    }

    /// Most real lines have one detail, the size, and no file count. Its path must not keep the "(11MB)".
    func testSingleDetailLineGivesSizeAndCleanPath() throws {
        let text = """
            Would remove: /Users/me/Library/Caches/Homebrew/openssl@3--3.6.4 (11MB)
            Would remove: /Users/me/Library/Caches/Homebrew/ca-certificates--2026-08-13 (112.2KB)
            """
        let preview = HomebrewCleanup.parsePreview(text)
        let openssl = try XCTUnwrap(preview.items.first { $0.path.contains("openssl") })
        XCTAssertEqual(openssl.path, "/Users/me/Library/Caches/Homebrew/openssl@3--3.6.4")
        XCTAssertEqual(openssl.bytes, 11 * 1024 * 1024)
        XCTAssertNil(openssl.files)
        let certificates = try XCTUnwrap(preview.items.first { $0.path.contains("ca-certificates") })
        XCTAssertEqual(certificates.path, "/Users/me/Library/Caches/Homebrew/ca-certificates--2026-08-13")
        XCTAssertEqual(certificates.bytes, 114_893)
    }
}
