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
    /// Docker's current context talks to a Docker engine on another computer (ssh://, tcp://, or a socket outside
    /// the usual folders). Nothing is read or removed here.
    case otherMachine
    case ready(DockerUsage)
}

/// The things `DockerSpace.prune` can remove.
///
/// The order is the order they run in. Volumes go before stopped containers: a volume that only a stopped container
/// used is not an unused volume until that container is gone, so pruning containers first would free volumes the
/// sheet never showed.
public enum DockerPruneKind: String, CaseIterable, Sendable {
    /// Images no container uses (`docker image prune -a`). They can be downloaded again.
    case unusedImages
    /// The build cache (`docker builder prune -a`). Builds are slower the next time.
    case buildCache
    /// Volumes no container uses (`docker volume prune`). Volumes hold data that can NOT be recovered once removed,
    /// so the UI keeps this one unchecked and asks for confirmation.
    case unusedVolumes
    /// Stopped containers (`docker container prune`). Their saved state is lost, but nothing else.
    case stoppedContainers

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
///
/// Every command names the current Docker context explicitly (`docker --context <name> …`), and only runs when that
/// context talks to a socket on this Mac. A context that points at another computer is left alone: Docker would
/// otherwise prune that machine.
public struct DockerSpace: Sendable {
    public let home: String
    public let runner: any ToolRunning
    let exists: @Sendable (String) -> Bool

    /// Timeout for `docker system df`.
    static let usageTimeout: TimeInterval = 30
    /// Timeout for each prune command. Pruning a large build cache can take minutes.
    static let pruneTimeout: TimeInterval = 600
    /// Timeout for the quick `docker context` questions.
    static let contextTimeout: TimeInterval = 15
    /// `DOCKER_HOST` is blanked for every command, so the context decides where Docker goes, not the environment.
    static let environment = ["DOCKER_HOST": ""]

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

    /// Docker's disk use. Runs `docker system df` only when Docker is installed and its current context is a local
    /// socket.
    public func usage() -> DockerUsageState {
        switch target() {
        case .notInstalled: return .notInstalled
        case .unreadable: return .notRunning
        case .otherMachine: return .otherMachine
        case .local(let docker, let context):
            guard let output = runner.run(docker, Self.arguments(context, ["system", "df", "--format", "{{json .}}"]),
                                          timeout: Self.usageTimeout, environment: Self.environment),
                  output.status == 0 else { return .notRunning }
            return .ready(Self.parseUsage(output.text))
        }
    }

    /// Where Docker commands go, decided before any of them runs.
    enum Target {
        case notInstalled
        /// Installed, but the context could not be read.
        case unreadable
        /// The context points at a socket or host that is not on this Mac.
        case otherMachine
        case local(docker: String, context: String)
    }

    /// Reads the current context and its endpoint. Only a `unix://` socket in the usual Docker folders counts as local.
    func target() -> Target {
        guard let docker = locate() else { return .notInstalled }
        guard let show = runner.run(docker, ["context", "show"], timeout: Self.contextTimeout,
                                    environment: Self.environment),
              show.status == 0 else { return .unreadable }
        let context = show.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !context.isEmpty, !context.contains(" ") else { return .unreadable }
        guard let inspect = runner.run(docker, ["context", "inspect", context, "--format", "{{.Endpoints.docker.Host}}"],
                                       timeout: Self.contextTimeout, environment: Self.environment),
              inspect.status == 0 else { return .unreadable }
        let host = inspect.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isLocalSocket(host, home: home) else { return .otherMachine }
        return .local(docker: docker, context: context)
    }

    /// Whether a Docker endpoint is a socket in one of the usual local folders: `/var/run` (or its private twin),
    /// or Docker Desktop's, OrbStack's, Colima's or Rancher Desktop's folder under home.
    static func isLocalSocket(_ host: String, home: String) -> Bool {
        let scheme = "unix://"
        guard host.hasPrefix(scheme) else { return false }
        let path = String(host.dropFirst(scheme.count))
        guard !path.split(separator: "/").contains(".."), path.hasSuffix(".sock") else { return false }
        let folders = ["/var/run/", "/private/var/run/", home + "/.docker/", home + "/.orbstack/",
                       home + "/.colima/", home + "/.rd/"]
        return folders.contains { path.hasPrefix($0) }
    }

    /// Docker's own arguments with the context named, so the command never depends on the current context.
    static func arguments(_ context: String, _ arguments: [String]) -> [String] {
        ["--context", context] + arguments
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
    /// Returns `.notInstalled` (nothing run) when Docker is not installed, and `.failed` when its context is unreadable
    /// or points at another computer (nothing run then either). Otherwise `.ready` with one result per kind, where a
    /// failed kind has `succeeded == false`. A daemon that is not running shows up as failures.
    public func prune(_ kinds: Set<DockerPruneKind>) -> ToolQuery<DockerPruneReport> {
        switch target() {
        case .notInstalled:
            return .notInstalled
        case .unreadable, .otherMachine:
            return .failed
        case .local(let docker, let context):
            var results: [DockerPruneResult] = []
            for kind in DockerPruneKind.allCases where kinds.contains(kind) {
                results.append(prune(kind, docker: docker, context: context))
            }
            return .ready(DockerPruneReport(results: results))
        }
    }

    private func prune(_ kind: DockerPruneKind, docker: String, context: String) -> DockerPruneResult {
        switch kind {
        case .unusedImages:
            return runPrune(kind, docker: docker, context: context, [["image", "prune", "-a", "-f"]])
        case .buildCache:
            return runPrune(kind, docker: docker, context: context, [["builder", "prune", "-a", "-f"]])
        case .unusedVolumes:
            // Older Docker versions do not accept -a for volume prune; retry without it when the first try fails.
            return runPrune(kind, docker: docker, context: context,
                            [["volume", "prune", "-a", "-f"], ["volume", "prune", "-f"]])
        case .stoppedContainers:
            return runPrune(kind, docker: docker, context: context, [["container", "prune", "-f"]])
        }
    }

    /// Runs the first argument list; if it exits with an error, runs the next one. The timeouts are not retried.
    private func runPrune(_ kind: DockerPruneKind, docker: String, context: String, _ attempts: [[String]]) -> DockerPruneResult {
        for arguments in attempts {
            guard let output = runner.run(docker, Self.arguments(context, arguments), timeout: Self.pruneTimeout,
                                          environment: Self.environment) else {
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
