import Foundation

/// The kinds of Docker data that `docker system df` reports.
public enum DockerUsageKind: String, CaseIterable, Sendable {
    case images, containers, localVolumes, buildCache
}

/// How much one kind of Docker data takes, and how much of it Docker says it could reclaim.
public struct DockerUsageRow: Sendable, Equatable {
    public let kind: DockerUsageKind
    public let totalCount: Int
    public let activeCount: Int
    /// Everything of this kind on disk, in bytes.
    public let size: Int64
    /// The part Docker says is unused and could be removed, in bytes.
    public let reclaimable: Int64

    public init(kind: DockerUsageKind, totalCount: Int, activeCount: Int, size: Int64, reclaimable: Int64) {
        self.kind = kind
        self.totalCount = totalCount
        self.activeCount = activeCount
        self.size = size
        self.reclaimable = reclaimable
    }
}

/// Docker's disk use, from `docker system df`.
public struct DockerUsage: Sendable, Equatable {
    /// One row for each kind Docker reported, in Docker's order.
    public let rows: [DockerUsageRow]

    public init(rows: [DockerUsageRow]) { self.rows = rows }

    public var size: Int64 { rows.reduce(0) { $0 + $1.size } }
    public var reclaimable: Int64 { rows.reduce(0) { $0 + $1.reclaimable } }

    public func row(_ kind: DockerUsageKind) -> DockerUsageRow? { rows.first { $0.kind == kind } }
}

/// What `DockerSpace.usage()` found.
public enum DockerUsageState: Sendable, Equatable {
    /// No Docker command-line tool is installed at a known place. Nothing was run.
    case notInstalled
    /// Docker is installed but its engine did not answer, so it is probably not running.
    case notRunning
    case ready(DockerUsage)
}

/// The things `DockerSpace.prune` can remove.
public enum DockerPruneKind: String, CaseIterable, Sendable {
    /// Images no container uses (`docker image prune -a`). They can be downloaded again.
    case unusedImages
    /// Stopped containers (`docker container prune`). Their saved state is lost, but nothing else.
    case stoppedContainers
    /// The build cache (`docker builder prune -a`). Builds are slower the next time.
    case buildCache
    /// Volumes no container uses (`docker volume prune`). Volumes hold data that can NOT be recovered once removed,
    /// so the UI keeps this one unchecked and asks for confirmation.
    case unusedVolumes

    /// True for kinds whose removal can lose data that cannot be downloaded again.
    public var losesData: Bool { self == .unusedVolumes }
}

/// What one prune command did.
public struct DockerPruneResult: Sendable, Equatable {
    public let kind: DockerPruneKind
    /// False when the command failed or timed out. Nothing was reported as reclaimed then.
    public let succeeded: Bool
    /// The space Docker reported as reclaimed ("Total reclaimed space"), or 0.
    public let reclaimedBytes: Int64

    public init(kind: DockerPruneKind, succeeded: Bool, reclaimedBytes: Int64) {
        self.kind = kind
        self.succeeded = succeeded
        self.reclaimedBytes = reclaimedBytes
    }
}

/// The results of a prune run, in the order of `DockerPruneKind.allCases`.
public struct DockerPruneReport: Sendable, Equatable {
    public let results: [DockerPruneResult]

    public init(results: [DockerPruneResult]) { self.results = results }

    public var reclaimedBytes: Int64 { results.reduce(0) { $0 + $1.reclaimedBytes } }
    public var allSucceeded: Bool { results.allSatisfy(\.succeeded) }
}

/// Reads and prunes Docker's disk use through the `docker` command-line tool. Nothing runs unless a Docker tool
/// is found at one of the known paths. Tests and the flow test pass a `FakeToolRunner`.
public struct DockerSpace: Sendable {
    public let home: String
    public let runner: any ToolRunning
    let exists: @Sendable (String) -> Bool

    /// Timeout for `docker system df`.
    static let usageTimeout: TimeInterval = 30
    /// Timeout for each prune command. Pruning a large build cache can take minutes.
    static let pruneTimeout: TimeInterval = 600

    public init(home: String = NSHomeDirectory(), runner: any ToolRunning = SystemToolRunner(),
                exists: @escaping @Sendable (String) -> Bool = ToolLocator.defaultExists) {
        self.home = home
        self.runner = runner
        self.exists = exists
    }

    /// The places Docker's command-line tool is installed, in the order they are tried.
    public static func candidatePaths(home: String) -> [String] {
        [
            "/usr/local/bin/docker",
            "/opt/homebrew/bin/docker",
            "/Applications/Docker.app/Contents/Resources/bin/docker",
            home + "/.docker/bin/docker",
            home + "/.orbstack/bin/docker",
        ]
    }

    /// The installed `docker` executable, or nil when there is none.
    public func locate() -> String? {
        ToolLocator.firstInstalled(Self.candidatePaths(home: home), exists: exists)
    }

    /// Docker's disk use. Runs `docker system df` only when Docker is installed.
    public func usage() -> DockerUsageState {
        guard let docker = locate() else { return .notInstalled }
        guard let output = runner.run(docker, ["system", "df", "--format", "{{json .}}"], timeout: Self.usageTimeout),
              output.status == 0 else { return .notRunning }
        return .ready(Self.parseUsage(output.text))
    }

    /// Parses `docker system df --format '{{json .}}'`: one JSON object per line. Unreadable lines are skipped.
    public static func parseUsage(_ text: String) -> DockerUsage {
        var rows: [DockerUsageRow] = []
        for line in text.split(whereSeparator: \.isNewline) {
            guard let data = line.trimmingCharacters(in: .whitespaces).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let typeName = object["Type"] as? String,
                  let kind = usageKind(forTypeName: typeName) else { continue }
            let reclaimable = (object["Reclaimable"] as? String).flatMap { ToolSize.bytes($0, base: 1000) } ?? 0
            rows.append(DockerUsageRow(
                kind: kind,
                totalCount: intValue(object["TotalCount"]),
                activeCount: intValue(object["Active"]),
                size: (object["Size"] as? String).flatMap { ToolSize.bytes($0, base: 1000) } ?? 0,
                reclaimable: reclaimable))
        }
        return DockerUsage(rows: rows)
    }

    static func usageKind(forTypeName name: String) -> DockerUsageKind? {
        switch name {
        case "Images": return .images
        case "Containers": return .containers
        case "Local Volumes": return .localVolumes
        case "Build Cache": return .buildCache
        default: return nil
        }
    }

    /// Docker writes counts as strings, but accept numbers too.
    private static func intValue(_ value: Any?) -> Int {
        if let text = value as? String { return Int(text) ?? 0 }
        if let number = value as? NSNumber { return number.intValue }
        return 0
    }

    /// Removes the chosen kinds of unused Docker data, one command each, in `DockerPruneKind` order.
    /// Returns `.notInstalled` (nothing run) when Docker is not installed; otherwise `.ready` with one result per
    /// kind, where a failed kind has `succeeded == false`. A daemon that is not running shows up as failures.
    public func prune(_ kinds: Set<DockerPruneKind>) -> ToolQuery<DockerPruneReport> {
        guard let docker = locate() else { return .notInstalled }
        var results: [DockerPruneResult] = []
        for kind in DockerPruneKind.allCases where kinds.contains(kind) {
            results.append(prune(kind, docker: docker))
        }
        return .ready(DockerPruneReport(results: results))
    }

    private func prune(_ kind: DockerPruneKind, docker: String) -> DockerPruneResult {
        switch kind {
        case .unusedImages:
            return runPrune(kind, docker: docker, [["image", "prune", "-a", "-f"]])
        case .stoppedContainers:
            return runPrune(kind, docker: docker, [["container", "prune", "-f"]])
        case .buildCache:
            return runPrune(kind, docker: docker, [["builder", "prune", "-a", "-f"]])
        case .unusedVolumes:
            // Older Docker versions do not accept -a for volume prune; retry without it when the first try fails.
            return runPrune(kind, docker: docker, [["volume", "prune", "-a", "-f"], ["volume", "prune", "-f"]])
        }
    }

    /// Runs the first argument list; if it exits with an error, runs the next one. The timeouts are not retried.
    private func runPrune(_ kind: DockerPruneKind, docker: String, _ attempts: [[String]]) -> DockerPruneResult {
        for arguments in attempts {
            guard let output = runner.run(docker, arguments, timeout: Self.pruneTimeout) else {
                return DockerPruneResult(kind: kind, succeeded: false, reclaimedBytes: 0)
            }
            if output.status == 0 {
                return DockerPruneResult(kind: kind, succeeded: true, reclaimedBytes: Self.reclaimed(in: output.text))
            }
        }
        return DockerPruneResult(kind: kind, succeeded: false, reclaimedBytes: 0)
    }

    /// The bytes on the "Total reclaimed space: 1.2GB" line, or 0 when there is none.
    public static func reclaimed(in text: String) -> Int64 {
        let prefix = "Total reclaimed space:"
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix(prefix) {
                return ToolSize.bytes(String(trimmed.dropFirst(prefix.count)), base: 1000) ?? 0
            }
        }
        return 0
    }
}
