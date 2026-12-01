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

    /// The current context is `desktop-linux`, and its endpoint is the socket Docker Desktop makes under home.
    private func localReplies(host: String? = nil) -> [String: Command.Output] {
        [
            "docker context show": FakeToolRunner.reply("desktop-linux\n"),
            "docker context inspect desktop-linux --format {{.Endpoints.docker.Host}}":
                FakeToolRunner.reply((host ?? "unix://" + home + "/.docker/run/docker.sock") + "\n"),
        ]
    }

    /// A reply for a command that names the local context, such as `docker --context desktop-linux image prune -a -f`.
    private func inContext(_ arguments: String) -> String {
        "docker --context desktop-linux " + arguments
    }

    private func replies(_ extra: [String: Command.Output], host: String? = nil) -> FakeToolRunner {
        var all = localReplies(host: host)
        all[inContext("system df --format {{json .}}")] = FakeToolRunner.reply(dfOutput)
        for (key, value) in extra { all[key] = value }
        return FakeToolRunner(replies: all)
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
        let runner = replies([:], host: "unix://" + home + "/.orbstack/run/docker.sock")
        let docker = space(installed: [orbstack], runner: runner)
        guard case .ready = docker.usage() else { return XCTFail("expected ready") }
        XCTAssertEqual(runner.calls.first?.executable, orbstack)
    }

    func testDaemonDownIsNotRunning() {
        let runner = replies([
            inContext("system df --format {{json .}}"): FakeToolRunner.reply(
                "Cannot connect to the Docker daemon at unix:///var/run/docker.sock.", status: 1),
        ])
        XCTAssertEqual(space(installed: [dockerPath], runner: runner).usage(), .notRunning)
    }

    func testUnreadableContextIsNotRunningAndRunsNothingElse() {
        let runner = FakeToolRunner(replies: ["docker context show": FakeToolRunner.reply("", status: 1)])
        let docker = space(installed: [dockerPath], runner: runner)
        XCTAssertEqual(docker.usage(), .notRunning)
        XCTAssertEqual(docker.prune([.unusedImages]), .failed)
        XCTAssertTrue(runner.calls.allSatisfy { $0.key == "docker context show" }, "only the context may be asked: \(runner.calls.map(\.key))")
    }

    /// A context that points at another computer must never be read or pruned: Docker would act on that machine.
    func testRemoteContextIsLeftAlone() {
        for host in ["ssh://tuan@build-box", "tcp://10.0.0.5:2375", "unix:///Users/other/custom.sock",
                     "unix:///var/run/../../Users/tuan/x.sock", "npipe:////./pipe/docker_engine", ""] {
            let runner = replies([:], host: host)
            let docker = space(installed: [dockerPath], runner: runner)
            XCTAssertEqual(docker.usage(), .otherMachine, host)
            XCTAssertEqual(docker.prune([.unusedImages, .buildCache, .unusedVolumes, .stoppedContainers]), .failed, host)
            XCTAssertFalse(runner.calls.contains { $0.arguments.contains("system") || $0.arguments.contains("prune") },
                           "nothing may be read or pruned on \(host): \(runner.calls.map(\.key))")
        }
    }

    func testLocalSocketFoldersAreRecognised() {
        XCTAssertTrue(DockerSpace.isLocalSocket("unix:///var/run/docker.sock", home: home))
        XCTAssertTrue(DockerSpace.isLocalSocket("unix:///Users/tester/.docker/run/docker.sock", home: home))
        XCTAssertTrue(DockerSpace.isLocalSocket("unix:///Users/tester/.orbstack/run/docker.sock", home: home))
        XCTAssertTrue(DockerSpace.isLocalSocket("unix:///Users/tester/.colima/default/docker.sock", home: home))
        XCTAssertTrue(DockerSpace.isLocalSocket("unix:///Users/tester/.rd/docker.sock", home: home))
        XCTAssertFalse(DockerSpace.isLocalSocket("unix:///Users/tester/.docker/run/docker.sock.bak", home: home))
        XCTAssertFalse(DockerSpace.isLocalSocket("tcp://127.0.0.1:2375", home: home))
        XCTAssertFalse(DockerSpace.isLocalSocket("unix:///Users/tester/Library/x.sock", home: home))
    }

    /// Every command names the context, and blanks DOCKER_HOST, so the context decides where it goes.
    func testEveryCommandNamesTheContextAndBlanksDockerHost() {
        let runner = replies([
            inContext("image prune -a -f"): FakeToolRunner.reply("Total reclaimed space: 1kB\n"),
        ])
        _ = space(installed: [dockerPath], runner: runner).usage()
        _ = space(installed: [dockerPath], runner: runner).prune([.unusedImages])
        // The two context questions come first and are the only commands without the flag.
        let named = runner.calls.filter { $0.arguments.first != "context" }
        XCTAssertEqual(named.count, 2, "the usage and the prune")
        XCTAssertTrue(named.allSatisfy { $0.arguments.prefix(2) == ["--context", "desktop-linux"] }, "\(named.map(\.key))")
        XCTAssertTrue(runner.calls.allSatisfy { $0.environment == ["DOCKER_HOST": ""] })
    }

    func testTimeoutIsNotRunning() {
        // No canned reply: the fake behaves like a command that timed out.
        let runner = FakeToolRunner()
        XCTAssertEqual(space(installed: [dockerPath], runner: runner).usage(), .notRunning)
    }

    func testParsesUsageRows() throws {
        let runner = replies([:])
        guard case .ready(let usage) = space(installed: [dockerPath], runner: runner).usage() else {
            return XCTFail("expected ready")
        }
        XCTAssertEqual(runner.calls.last?.arguments, ["--context", "desktop-linux", "system", "df", "--format", "{{json .}}"])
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

    func testPruneOrderPutsVolumesBeforeContainers() {
        XCTAssertEqual(DockerPruneKind.allCases, [.unusedImages, .buildCache, .unusedVolumes, .stoppedContainers])
    }

    func testPruneRunsEachKindWithItsCommandInOrder() {
        let runner = replies([
            inContext("image prune -a -f"): FakeToolRunner.reply("Deleted Images:\nuntagged: x\n\nTotal reclaimed space: 1.2GB\n"),
            inContext("container prune -f"): FakeToolRunner.reply("Total reclaimed space: 0B\n"),
            inContext("builder prune -a -f"): FakeToolRunner.reply("Total reclaimed space: 3.2GB\n"),
        ])
        let outcome = space(installed: [dockerPath], runner: runner).prune([.unusedImages, .stoppedContainers, .buildCache])
        guard case .ready(let report) = outcome else { return XCTFail("expected ready") }
        XCTAssertEqual(report.results.map(\.kind), [.unusedImages, .buildCache, .stoppedContainers])
        XCTAssertTrue(report.allSucceeded)
        XCTAssertEqual(report.reclaimedBytes, 4_400_000_000)
        XCTAssertEqual(runner.calls.filter { $0.arguments.first != "context" }.map(\.key), [
            inContext("image prune -a -f"), inContext("builder prune -a -f"), inContext("container prune -f"),
        ])
    }

    /// Volumes are pruned before stopped containers, so a volume that only a stopped container used is not freed
    /// without the sheet having counted it.
    func testVolumesArePrunedBeforeStoppedContainers() {
        let runner = replies([:])
        _ = space(installed: [dockerPath], runner: runner).prune([.stoppedContainers, .unusedVolumes])
        let pruned = runner.calls.filter { $0.arguments.contains("prune") }.map { $0.arguments[2] }
        XCTAssertEqual(pruned, ["volume", "container"])
    }

    func testVolumePruneFallsBackWithoutDashA() {
        let runner = replies([
            // Older Docker: -a is an unknown flag, so the command fails.
            inContext("volume prune -a -f"): FakeToolRunner.reply("", status: 125),
            inContext("volume prune -f"): FakeToolRunner.reply("Total reclaimed space: 512MB\n"),
        ])
        let outcome = space(installed: [dockerPath], runner: runner).prune([.unusedVolumes])
        guard case .ready(let report) = outcome else { return XCTFail("expected ready") }
        XCTAssertEqual(report.results, [DockerPruneResult(kind: .unusedVolumes, succeeded: true, reclaimedBytes: 512_000_000)])
        XCTAssertEqual(runner.calls.filter { $0.arguments.first != "context" }.map(\.key),
                       [inContext("volume prune -a -f"), inContext("volume prune -f")])
    }

    func testVolumePruneNoRetryWhenFirstTryWorks() {
        let runner = replies([
            inContext("volume prune -a -f"): FakeToolRunner.reply("Total reclaimed space: 1kB\n"),
        ])
        _ = space(installed: [dockerPath], runner: runner).prune([.unusedVolumes])
        XCTAssertEqual(runner.calls.filter { $0.arguments.contains("prune") }.map(\.key), [inContext("volume prune -a -f")])
    }

    func testFailedAndTimedOutPruneKindsAreReportedNotHidden() {
        // Build cache: no reply (timeout). Images: daemon error. Containers: succeeds.
        let runner = replies([
            inContext("image prune -a -f"): FakeToolRunner.reply("Cannot connect", status: 1),
            inContext("container prune -f"): FakeToolRunner.reply("Total reclaimed space: 1kB\n"),
        ])
        let outcome = space(installed: [dockerPath], runner: runner)
            .prune([.unusedImages, .stoppedContainers, .buildCache])
        guard case .ready(let report) = outcome else { return XCTFail("expected ready") }
        XCTAssertFalse(report.allSucceeded)
        XCTAssertEqual(report.results.map(\.kind), [.unusedImages, .buildCache, .stoppedContainers])
        XCTAssertEqual(report.results.map(\.succeeded), [false, false, true])
        XCTAssertEqual(report.results.map(\.reclaimedBytes), [0, 0, 1_000])
        XCTAssertEqual(runner.calls.filter { $0.arguments.contains("prune") }.count, 3, "a timed out command is not retried")
    }

    func testVolumesAreMarkedAsDataLoss() {
        XCTAssertTrue(DockerPruneKind.unusedVolumes.losesData)
        XCTAssertFalse(DockerPruneKind.unusedImages.losesData)
        XCTAssertFalse(DockerPruneKind.buildCache.losesData)
    }
}
