import Foundation

/// One item that `brew cleanup` would remove, such as an old download in Homebrew's cache.
public struct HomebrewCleanupItem: Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let path: String
    /// Space it takes, in bytes. 0 when Homebrew did not say.
    public let bytes: Int64
    /// How many files it holds, when Homebrew says so.
    public let files: Int?

    public init(path: String, bytes: Int64, files: Int?) {
        self.path = path
        self.bytes = bytes
        self.files = files
    }
}

/// What `brew cleanup --prune=all --dry-run` would remove.
public struct HomebrewCleanupPreview: Sendable, Equatable {
    /// Largest first.
    public let items: [HomebrewCleanupItem]
    /// The total Homebrew reports ("would free approximately …"), or the sum of the items when it is missing.
    public let totalBytes: Int64

    public init(items: [HomebrewCleanupItem], totalBytes: Int64) {
        self.items = items
        self.totalBytes = totalBytes
    }
}

/// Previews and runs Homebrew's cache cleanup through the `brew` command-line tool. Nothing runs unless brew is
/// installed at /opt/homebrew or /usr/local. Tests and the flow test pass a `FakeToolRunner`.
public struct HomebrewCleanup: Sendable {
    public let runner: any ToolRunning
    let exists: @Sendable (String) -> Bool

    /// The environment that keeps brew from updating, sending analytics, or cleaning up on its own during a run.
    static let quietEnvironment = [
        "HOMEBREW_NO_AUTO_UPDATE": "1",
        "HOMEBREW_NO_ANALYTICS": "1",
        "HOMEBREW_NO_INSTALL_CLEANUP": "1",
    ]
    static let previewTimeout: TimeInterval = 120
    static let runTimeout: TimeInterval = 900

    public init(runner: any ToolRunning = SystemToolRunner(),
                exists: @escaping @Sendable (String) -> Bool = ToolLocator.defaultExists) {
        self.runner = runner
        self.exists = exists
    }

    /// The places Homebrew's `brew` is installed, in the order they are tried.
    public static let candidatePaths = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]

    /// The installed `brew` executable, or nil when there is none.
    public func locate() -> String? {
        ToolLocator.firstInstalled(Self.candidatePaths, exists: exists)
    }

    /// What a cleanup would remove, from `brew cleanup --prune=all --dry-run`. Nothing is removed.
    public func preview() -> ToolQuery<HomebrewCleanupPreview> {
        guard let brew = locate() else { return .notInstalled }
        guard let output = runner.run(brew, ["cleanup", "--prune=all", "--dry-run"], timeout: Self.previewTimeout,
                                      environment: Self.quietEnvironment),
              output.status == 0 else { return .failed }
        return .ready(Self.parsePreview(output.text))
    }

    /// Runs `brew cleanup --prune=all`. Returns the bytes Homebrew reports as freed (0 when it does not say).
    public func run() -> ToolQuery<Int64> {
        guard let brew = locate() else { return .notInstalled }
        guard let output = runner.run(brew, ["cleanup", "--prune=all"], timeout: Self.runTimeout,
                                      environment: Self.quietEnvironment),
              output.status == 0 else { return .failed }
        return .ready(Self.approximateBytes(in: output.text, verb: "has freed") ?? 0)
    }

    /// Parses dry-run output: "Would remove: <path> (<n> files, <size>)" lines and a summary line
    /// "==> This operation would free approximately <size> of disk space.".
    public static func parsePreview(_ text: String) -> HomebrewCleanupPreview {
        let prefix = "Would remove: "
        var items: [HomebrewCleanupItem] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix(prefix) else { continue }
            var rest = String(line.dropFirst(prefix.count))
            var bytes: Int64 = 0
            var files: Int?
            // The details are in the last parentheses: "(12 files, 34.5MB)", or just "(11MB)" for a single file.
            if rest.hasSuffix(")"), let open = rest.range(of: " (", options: .backwards) {
                let details = rest[rest.index(open.lowerBound, offsetBy: 2)..<rest.index(before: rest.endIndex)]
                let parts = details.components(separatedBy: ", ")
                var understood = !parts.isEmpty
                for part in parts {
                    if part.contains("file") {
                        files = Int((part.split(separator: " ").first ?? "").replacingOccurrences(of: ",", with: ""))
                    } else if let size = ToolSize.bytes(part, base: 1024) {
                        bytes = size
                    } else {
                        understood = false
                    }
                }
                if understood {
                    rest = String(rest[..<open.lowerBound])
                }
            }
            let path = rest.trimmingCharacters(in: .whitespaces)
            guard !path.isEmpty else { continue }
            items.append(HomebrewCleanupItem(path: path, bytes: bytes, files: files))
        }
        items.sort { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.path < $1.path }
        let summed = items.reduce(Int64(0)) { $0 + $1.bytes }
        let total = approximateBytes(in: text, verb: "would free") ?? summed
        return HomebrewCleanupPreview(items: items, totalBytes: total)
    }

    /// The size in "…approximately <size> of disk space" after the given verb ("would free", "has freed"), or nil.
    public static func approximateBytes(in text: String, verb: String) -> Int64? {
        let marker = "\(verb) approximately "
        guard let range = text.range(of: marker) else { return nil }
        var tail = text[range.upperBound...]
        if let end = tail.range(of: " of disk") ?? tail.range(of: ".") ?? tail.range(of: "\n").map({ $0 }) {
            tail = tail[..<end.lowerBound]
        }
        return ToolSize.bytes(String(tail), base: 1024)
    }
}
