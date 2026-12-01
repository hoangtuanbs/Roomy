import Foundation
import XCTest
@testable import RoomyCore

/// Docker's disk use and prune, through a fake `docker`. No real Docker is run.
final class DockerSpaceTests: XCTestCase {
    private let home = "/Users/tester"
    private let dockerPath = "/usr/local/bin/docker"

    private let dfOutput = """
        {"Active":"2","Reclaimable":"1.2GB (45%)","Size":"2.675GB","TotalCount":"5","Type":"Images"}
        {"Active":"0","Reclaimable":"0B","Size":"0B","TotalCount":"0","Type":"Containers"}
        {"Active":"1","Reclaimable":"500MB (100%)","Size":"500MB","TotalCount":"3","Type":"Local Volumes"}
        {"Active":"0","Reclaimable":"3.2GB","Size":"3.2GB","TotalCount":"42","Type":"Build Cache"}

        """

    private func space(installed: Set<String>, runner: FakeToolRunner) -> DockerSpace {
        DockerSpace(home: home, runner: runner, exists: { installed.contains($0) })
    }

    func testNotInstalledRunsNothing() {
        let runner = FakeToolRunner()
        let docker = space(installed: [], runner: runner)
        XCTAssertEqual(docker.usage(), .notInstalled)
        XCTAssertEqual(docker.prune([.unusedImages, .buildCache]), .notInstalled)
        XCTAssertTrue(runner.calls.isEmpty, "no command may run when Docker is not installed")
    }

    func testFindsDockerAtKnownPathsOnly() {
        let orbstack = home + "/.orbstack/bin/docker"
        let runner = FakeToolRunner(replies: [
            "docker system df --format {{json .}}": FakeToolRunner.reply(dfOutput),
        ])
        let docker = space(installed: [orbstack], runner: runner)
        guard case .ready = docker.usage() else { return XCTFail("expected ready") }
        XCTAssertEqual(runner.calls.first?.executable, orbstack)
    }

    func testDaemonDownIsNotRunning() {
        let runner = FakeToolRunner(replies: [
            "docker system df --format {{json .}}": FakeToolRunner.reply(
                "Cannot connect to the Docker daemon at unix:///var/run/docker.sock.", status: 1),
        ])
        XCTAssertEqual(space(installed: [dockerPath], runner: runner).usage(), .notRunning)
    }

    func testTimeoutIsNotRunning() {
        // No canned reply: the fake behaves like a command that timed out.
        let runner = FakeToolRunner()
        XCTAssertEqual(space(installed: [dockerPath], runner: runner).usage(), .notRunning)
    }

    func testParsesUsageRows() throws {
        let runner = FakeToolRunner(replies: [
            "docker system df --format {{json .}}": FakeToolRunner.reply(dfOutput),
        ])
        guard case .ready(let usage) = space(installed: [dockerPath], runner: runner).usage() else {
            return XCTFail("expected ready")
        }
        XCTAssertEqual(usage.rows.count, 4)
        let images = try XCTUnwrap(usage.row(.images))
        XCTAssertEqual(images.totalCount, 5)
        XCTAssertEqual(images.activeCount, 2)
        XCTAssertEqual(images.size, 2_675_000_000)
        XCTAssertEqual(images.reclaimable, 1_200_000_000)
        XCTAssertEqual(usage.row(.containers)?.size, 0)
        XCTAssertEqual(usage.row(.localVolumes)?.reclaimable, 500_000_000)
        XCTAssertEqual(usage.row(.buildCache)?.reclaimable, 3_200_000_000)
        XCTAssertEqual(usage.reclaimable, 1_200_000_000 + 500_000_000 + 3_200_000_000)
        XCTAssertEqual(runner.calls.first?.arguments, ["system", "df", "--format", "{{json .}}"])
    }

    func testUsageSkipsUnknownAndBrokenLines() {
        let text = """
            not json at all
            {"Active":"0","Reclaimable":"0B","Size":"0B","TotalCount":"0","Type":"Plugins"}
            {"Active":1,"Reclaimable":"4kB (50%)","Size":"8kB","TotalCount":2,"Type":"Images"}

            """
        let usage = DockerSpace.parseUsage(text)
        XCTAssertEqual(usage.rows, [DockerUsageRow(kind: .images, totalCount: 2, activeCount: 1, size: 8_000,
                                                   reclaimable: 4_000)])
    }

    func testSizeParsingEdgeCases() {
        XCTAssertEqual(ToolSize.bytes("0B", base: 1000), 0)
        XCTAssertEqual(ToolSize.bytes("2.3GB (45%)", base: 1000), 2_300_000_000)
        XCTAssertEqual(ToolSize.bytes("1.2 GB", base: 1000), 1_200_000_000)
        XCTAssertEqual(ToolSize.bytes("500kB", base: 1000), 500_000)
        XCTAssertEqual(ToolSize.bytes("34.5MB", base: 1000), 34_500_000)
        XCTAssertEqual(ToolSize.bytes("1.5TB", base: 1000), 1_500_000_000_000)
        XCTAssertEqual(ToolSize.bytes("100 (100%)", base: 1000), 100, "a bare number is bytes")
        XCTAssertEqual(ToolSize.bytes("1.2GB (100%)", base: 1000), 1_200_000_000)
        XCTAssertNil(ToolSize.bytes("", base: 1000))
        XCTAssertNil(ToolSize.bytes("(45%)", base: 1000))
        XCTAssertNil(ToolSize.bytes("3 bananas", base: 1000))
    }

    func testPruneRunsEachKindWithItsCommand() {
        let runner = FakeToolRunner(replies: [
            "docker image prune -a -f": FakeToolRunner.reply("Deleted Images:\nuntagged: x\n\nTotal reclaimed space: 1.2GB\n"),
            "docker container prune -f": FakeToolRunner.reply("Total reclaimed space: 0B\n"),
            "docker builder prune -a -f": FakeToolRunner.reply("Total reclaimed space: 3.2GB\n"),
        ])
        let outcome = space(installed: [dockerPath], runner: runner).prune([.unusedImages, .stoppedContainers, .buildCache])
        guard case .ready(let report) = outcome else { return XCTFail("expected ready") }
        XCTAssertEqual(report.results.map(\.kind), [.unusedImages, .stoppedContainers, .buildCache])
        XCTAssertTrue(report.allSucceeded)
        XCTAssertEqual(report.reclaimedBytes, 4_400_000_000)
        XCTAssertEqual(runner.calls.map(\.key), [
            "docker image prune -a -f", "docker container prune -f", "docker builder prune -a -f",
        ])
    }

    func testVolumePruneFallsBackWithoutDashA() {
        let runner = FakeToolRunner(replies: [
            // Older Docker: -a is an unknown flag, so the command fails.
            "docker volume prune -a -f": FakeToolRunner.reply("", status: 125),
            "docker volume prune -f": FakeToolRunner.reply("Total reclaimed space: 512MB\n"),
        ])
        let outcome = space(installed: [dockerPath], runner: runner).prune([.unusedVolumes])
        guard case .ready(let report) = outcome else { return XCTFail("expected ready") }
        XCTAssertEqual(report.results, [DockerPruneResult(kind: .unusedVolumes, succeeded: true, reclaimedBytes: 512_000_000)])
        XCTAssertEqual(runner.calls.map(\.key), ["docker volume prune -a -f", "docker volume prune -f"])
    }

    func testVolumePruneNoRetryWhenFirstTryWorks() {
        let runner = FakeToolRunner(replies: [
            "docker volume prune -a -f": FakeToolRunner.reply("Total reclaimed space: 1kB\n"),
        ])
        _ = space(installed: [dockerPath], runner: runner).prune([.unusedVolumes])
        XCTAssertEqual(runner.calls.map(\.key), ["docker volume prune -a -f"])
    }

    func testFailedAndTimedOutPruneKindsAreReportedNotHidden() {
        // Build cache: no reply (timeout). Images: daemon error. Containers: succeeds.
        let runner = FakeToolRunner(replies: [
            "docker image prune -a -f": FakeToolRunner.reply("Cannot connect", status: 1),
            "docker container prune -f": FakeToolRunner.reply("Total reclaimed space: 1kB\n"),
        ])
        let outcome = space(installed: [dockerPath], runner: runner)
            .prune([.unusedImages, .stoppedContainers, .buildCache])
        guard case .ready(let report) = outcome else { return XCTFail("expected ready") }
        XCTAssertFalse(report.allSucceeded)
        XCTAssertEqual(report.results.map(\.succeeded), [false, true, false])
        XCTAssertEqual(report.results.map(\.reclaimedBytes), [0, 1_000, 0])
        XCTAssertEqual(runner.calls.count, 3, "a timed out command is not retried")
    }

    func testVolumesAreMarkedAsDataLoss() {
        XCTAssertTrue(DockerPruneKind.unusedVolumes.losesData)
        XCTAssertFalse(DockerPruneKind.unusedImages.losesData)
        XCTAssertFalse(DockerPruneKind.buildCache.losesData)
    }
}
