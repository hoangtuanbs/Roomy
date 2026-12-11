import Foundation

/// The kinds of project, told apart by the file in the project folder that marks them.
public enum ProjectKind: String, CaseIterable, Sendable {
    case git, node, rust, swift, python, go, gradle, maven, cocoapods, xcode, ruby, php, dart

    /// The name shown for the kind, such as "Node" or "Rust". Technology names are not translated.
    public var label: String {
        switch self {
        case .git: return "Git"
        case .node: return "Node"
        case .rust: return "Rust"
        case .swift: return "Swift"
        case .python: return "Python"
        case .go: return "Go"
        case .gradle: return "Gradle"
        case .maven: return "Maven"
        case .cocoapods: return "CocoaPods"
        case .xcode: return "Xcode"
        case .ruby: return "Ruby"
        case .php: return "PHP"
        case .dart: return "Dart"
        }
    }

    /// The exact file names that mark a project of each kind.
    static let markerNames: [String: ProjectKind] = [
        ".git": .git,
        "package.json": .node,
        "Cargo.toml": .rust,
        "Package.swift": .swift,
        "pyproject.toml": .python,
        "requirements.txt": .python,
        "setup.py": .python,
        "go.mod": .go,
        "build.gradle": .gradle,
        "build.gradle.kts": .gradle,
        "pom.xml": .maven,
        "Podfile": .cocoapods,
        "Gemfile": .ruby,
        "composer.json": .php,
        "pubspec.yaml": .dart,
    ]

    /// Folder names (by suffix) that mark an Xcode project or workspace.
    static let markerSuffixes: [String: ProjectKind] = ["xcodeproj": .xcode, "xcworkspace": .xcode]
}

/// Folders a project rebuilds from its sources. Each one only counts when the project has one of its markers.
public enum ProjectOutputKind: String, CaseIterable, Sendable {
    case nodeModules = "node_modules"
    case nextBuild = ".next"
    case nuxtBuild = ".nuxt"
    /// Cargo's `target` folder, or Maven's.
    case target
    case swiftBuild = ".build"
    case gradleBuild = "build"
    case gradleCache = ".gradle"
    case virtualEnv = ".venv"
    case venv
    case pycache = "__pycache__"
    case pods = "Pods"
    case derivedData = "DerivedData"
    case composerVendor = "vendor"
    case dartTool = ".dart_tool"

    /// The folder name, as it is on disk.
    public var folderName: String { rawValue }

    /// Any one of these project kinds makes the folder an output.
    var requiredMarkers: Set<ProjectKind> {
        switch self {
        case .nodeModules, .nextBuild, .nuxtBuild: return [.node]
        case .target: return [.rust, .maven]
        case .swiftBuild: return [.swift]
        case .gradleBuild, .gradleCache: return [.gradle]
        case .virtualEnv, .venv, .pycache: return [.python]
        case .pods: return [.cocoapods]
        case .derivedData: return [.xcode]
        case .composerVendor: return [.php]
        case .dartTool: return [.dart]
        }
    }
}

/// A folder inside a project that can be rebuilt, with what it takes on disk.
public struct ProjectOutput: Sendable, Identifiable, Hashable {
    public var id: String { path }
    public let path: String
    public let kind: ProjectOutputKind
    public let bytes: Int64

    public init(path: String, kind: ProjectOutputKind, bytes: Int64) {
        self.path = path
        self.kind = kind
        self.bytes = bytes
    }

    public var name: String { (path as NSString).lastPathComponent }
}

/// A project folder that has not been touched for a while and still holds rebuildable outputs.
public struct OldProject: Sendable, Identifiable, Hashable {
    public var id: String { path }
    public let path: String
    /// The folder name.
    public let name: String
    /// The newest modification date of the project's files, leaving out its outputs and Git's own files.
    public let lastTouched: Date
    /// The kinds of project found, in `ProjectKind` order.
    public let markers: [ProjectKind]
    /// Largest first.
    public let outputs: [ProjectOutput]

    public init(path: String, name: String, lastTouched: Date, markers: [ProjectKind], outputs: [ProjectOutput]) {
        self.path = path
        self.name = name
        self.lastTouched = lastTouched
        self.markers = markers
        self.outputs = outputs.sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.path < $1.path }
    }

    public var totalBytes: Int64 { outputs.reduce(0) { $0 + $1.bytes } }
}

/// Finds old projects and the rebuildable outputs inside them. It only looks: removing the outputs goes through
/// the usual Trash path (`CleanupService`), and everything found is a candidate for the user to review.
///
/// The search can run over a `ScanTree` already in memory, which knows every size, or over folders on disk.
/// Both calls block while they work, so call them off the main thread.
public struct OldProjectFinder: Sendable {
    public let homePath: String
    /// The reference point for "untouched for". Injected so tests and callers can pick the moment.
    public var now: Date
    /// A project is listed only when nothing in it changed for at least this long. Defaults to 90 days.
    public var minimumAge: TimeInterval
    /// How many folder levels below each root are searched for projects.
    public var maxDepth = 6
    /// The most files and folders read to work out when one project was last touched. Past this, the project counts
    /// as recently touched and is skipped, because a folder that big is most likely in use.
    public var maxEntriesPerProject = 20_000
    let policy: SafetyPolicy

    /// Package bundles and folders that are never searched, such as apps and Xcode projects.
    static let bundleExtensions: Set<String> = [
        "app", "framework", "bundle", "plugin", "xcodeproj", "xcworkspace", "photoslibrary", "playground",
        "pvm", "vmwarevm", "utm", "avd",
    ]

    public init(homePath: String = NSHomeDirectory(), now: Date = Date(), minimumAge: TimeInterval = 90 * 86_400) {
        self.homePath = DiskScanner.standardize(homePath)
        self.now = now
        self.minimumAge = minimumAge
        self.policy = SafetyPolicy(homePath: homePath)
    }

    /// The folders searched when none are given: the usual places projects live under home, when they exist.
    public static func defaultRoots(homePath: String = NSHomeDirectory()) -> [String] {
        let home = DiskScanner.standardize(homePath)
        let names = ["Developer", "Projects", "Code", "code", "src", "Sites", "repos", "git", "GitHub", "Documents", "Desktop"]
        var seen = Set<String>()
        return names.compactMap { name -> String? in
            let path = home + "/" + name
            // The file system may ignore letter case, so "Code" and "code" are one folder.
            guard seen.insert(path.lowercased()).inserted else { return nil }
            return DirectoryReader.entry(atPath: path)?.kind == .directory ? path : nil
        }
    }

    /// Searches a scan that is already in memory, starting at its root. The scan only lists folders and sizes; the
    /// "last touched" dates are read from the disk again, because a scan can be older than the files. A scan whose
    /// root is not the home folder is not used: the default roots are searched instead.
    public func find(in tree: ScanTree) -> [OldProject] {
        guard DiskScanner.standardize(tree.rootPath) == homePath else { return find(roots: nil) }
        return search(TreeProjectSource(tree: tree), roots: [(tree.rootPath, ScanTree.root)])
    }

    /// Searches folders on disk, `roots` or the default roots under home. Symbolic links are never followed.
    public func find(roots: [String]? = nil) -> [OldProject] {
        let paths = (roots ?? Self.defaultRoots(homePath: homePath)).map(DiskScanner.standardize)
        return search(DiskProjectSource(), roots: paths.map { ($0, $0) })
    }

    // MARK: Search

    /// A folder waiting to be searched. `inRecentProject` is true below a project that was touched recently.
    private struct Visit<Node> {
        let path: String
        let node: Node
        let depth: Int
        let inRecentProject: Bool
    }

    private func search<Source: ProjectTreeSource>(_ source: Source, roots: [(path: String, node: Source.Node)]) -> [OldProject] {
        let cutoff = now.addingTimeInterval(-minimumAge)
        let library = (homePath + "/Library").lowercased()
        var found: [OldProject] = []
        var seen = Set<String>()
        var stack = roots.map { Visit(path: $0.path, node: $0.node, depth: 0, inRecentProject: false) }

        while let visit = stack.popLast() {
            if Task.isCancelled { break }
            if SafetyPolicy.isSameOrInside(visit.path.lowercased(), library) { continue }
            let children = source.children(of: visit.node)
            let markers = Self.markers(in: children)
            let outputKinds = Self.outputKinds(in: children, markers: markers)
            let outputNames = Set(outputKinds.map(\.child.name))
            // A project nested in a project that was touched recently (a package in an active monorepo) is not listed.
            var insideRecent = visit.inRecentProject

            if !visit.inRecentProject, !markers.isEmpty, seen.insert(visit.path).inserted {
                let touched = lastTouched(atPath: visit.path, outputNames: outputNames)
                if touched >= cutoff {
                    insideRecent = true
                } else if let project = project(source, path: visit.path, markers: markers, outputs: outputKinds, touched: touched) {
                    found.append(project)
                }
            }

            guard visit.depth < maxDepth else { continue }
            for child in children where child.kind == .directory && Self.isSearchable(child.name) {
                // Outputs and node_modules hold other projects' files, not projects of their own.
                if child.name == "node_modules" || outputNames.contains(child.name) { continue }
                stack.append(Visit(path: DiskScanner.join(visit.path, child.name), node: child.node, depth: visit.depth + 1,
                                   inRecentProject: insideRecent))
            }
        }

        return found.sorted { $0.totalBytes != $1.totalBytes ? $0.totalBytes > $1.totalBytes : $0.path < $1.path }
    }

    /// One entry read while working out when a project was last touched.
    private struct Entry {
        let child: ProjectChild<String>
        let depth: Int
    }

    /// The newest modification date in the project, read from the disk. It counts the project's files, its folders'
    /// own dates, and the Git files that change with work (`.git/HEAD`, `index`, `FETCH_HEAD`, `logs/HEAD`). It does
    /// not walk into the top-level output folders or `node_modules` further down. A project with nothing left counts
    /// as old. Hitting the entry cap, or being cancelled, counts as recently touched (`distantFuture`), so a huge
    /// project that cannot be read to the end is never listed.
    private func lastTouched(atPath path: String, outputNames: Set<String>) -> Date {
        let disk = DiskProjectSource()
        var newest = Date.distantPast
        var stack = disk.children(of: path).map { Entry(child: $0, depth: 0) }
        var examined = 0
        while let entry = stack.popLast() {
            if Task.isCancelled || examined >= maxEntriesPerProject { return .distantFuture }
            examined += 1
            let child = entry.child
            if entry.depth == 0 {
                if child.name == ".git" {
                    newest = max(newest, gitActivity(atPath: child.node))
                    continue
                }
                if outputNames.contains(child.name) {
                    newest = max(newest, child.modified)
                    continue
                }
            }
            if child.name == "node_modules" { continue }
            newest = max(newest, child.modified)
            guard child.kind == .directory else { continue }
            for grandchild in disk.children(of: child.node) {
                stack.append(Entry(child: grandchild, depth: entry.depth + 1))
            }
        }
        return newest
    }

    /// The newest date of the Git files that change when work happens: HEAD, index, FETCH_HEAD and logs/HEAD.
    private func gitActivity(atPath gitPath: String) -> Date {
        let disk = DiskProjectSource()
        var newest = Date.distantPast
        for child in disk.children(of: gitPath) {
            if ["HEAD", "index", "FETCH_HEAD"].contains(child.name) {
                newest = max(newest, child.modified)
            } else if child.name == "logs", child.kind == .directory {
                for log in disk.children(of: child.node) where log.name == "HEAD" {
                    newest = max(newest, log.modified)
                }
            }
        }
        return newest
    }

    /// The project found in a folder, with the sizes of its outputs. Nil when no output is left to offer.
    private func project<Source: ProjectTreeSource>(_ source: Source, path: String, markers: Set<ProjectKind>,
                                                    outputs: [(child: ProjectChild<Source.Node>, kind: ProjectOutputKind)],
                                                    touched: Date) -> OldProject? {
        let sized = outputs.compactMap { output -> ProjectOutput? in
            let outputPath = DiskScanner.join(path, output.child.name)
            guard !policy.verdict(for: outputPath).isBlocked else { return nil }
            let bytes = source.bytes(of: output.child.node)
            guard bytes > 0 else { return nil }
            return ProjectOutput(path: outputPath, kind: output.kind, bytes: bytes)
        }
        guard !sized.isEmpty else { return nil }
        return OldProject(
            path: path,
            name: (path as NSString).lastPathComponent,
            lastTouched: touched,
            markers: ProjectKind.allCases.filter { markers.contains($0) },
            outputs: sized
        )
    }

    /// True when the project at `projectPath` still has a marker that makes a `kind` folder build output, such as
    /// package.json next to node_modules. Auto Clean checks this right before it moves an output.
    static func hasMarker(for kind: ProjectOutputKind, inProject projectPath: String) -> Bool {
        let markers = Self.markers(in: DiskProjectSource().children(of: projectPath))
        return !kind.requiredMarkers.isDisjoint(with: markers)
    }

    /// True when nothing in the project at `projectPath` changed within `minimumAge`, counted the way `find` counts it
    /// (its outputs and node_modules left out). A project too big to read to the end counts as touched.
    func isUntouched(projectPath: String) -> Bool {
        let children = DiskProjectSource().children(of: projectPath)
        let markers = Self.markers(in: children)
        guard !markers.isEmpty else { return false }
        let outputNames = Set(Self.outputKinds(in: children, markers: markers).map(\.child.name))
        return lastTouched(atPath: projectPath, outputNames: outputNames) < now.addingTimeInterval(-minimumAge)
    }

    /// The nearest folder above `projectPath` (below the home folder) that is itself a project and changed within
    /// `minimumAge`, or nil. A package of a monorepo someone works on is not old because its own files are.
    func activeEnclosingProject(of projectPath: String) -> String? {
        let home = homePath.lowercased()
        var folder = (DiskScanner.standardize(projectPath) as NSString).deletingLastPathComponent
        // Up to, not including, the home folder (or the top of the disk for projects outside home).
        while folder != "/", !folder.isEmpty, folder.lowercased() != home {
            if !Self.markers(in: DiskProjectSource().children(of: folder)).isEmpty, !isUntouched(projectPath: folder) {
                return folder
            }
            let parent = (folder as NSString).deletingLastPathComponent
            if parent == folder { break }
            folder = parent
        }
        return nil
    }

    /// The output folders directly inside a project. Only those whose marker the project has count.
    static func outputKinds<Node>(in children: [ProjectChild<Node>], markers: Set<ProjectKind>)
        -> [(child: ProjectChild<Node>, kind: ProjectOutputKind)] {
        children.compactMap { child in
            guard child.kind == .directory, let kind = ProjectOutputKind(rawValue: child.name),
                  !kind.requiredMarkers.isDisjoint(with: markers) else { return nil }
            return (child, kind)
        }
    }

    /// The kinds of project that a folder's entries mark it as.
    static func markers<Node>(in children: [ProjectChild<Node>]) -> Set<ProjectKind> {
        var found = Set<ProjectKind>()
        for child in children {
            if let kind = ProjectKind.markerNames[child.name] {
                found.insert(kind)
            } else if let kind = ProjectKind.markerSuffixes[(child.name as NSString).pathExtension] {
                found.insert(kind)
            }
        }
        return found
    }

    static func isSearchable(_ name: String) -> Bool {
        !name.hasPrefix(".") && !bundleExtensions.contains((name as NSString).pathExtension.lowercased())
    }
}

// MARK: Folder listings

/// One entry of a folder, as the project search sees it.
struct ProjectChild<Node> {
    let name: String
    let kind: NodeKind
    let modified: Date
    let node: Node
}

/// A listing of folders the project search can walk: the disk, or a scan already in memory.
protocol ProjectTreeSource {
    associatedtype Node
    /// The files and folders in a folder, without symbolic links, other kinds, or entries marked removed.
    func children(of node: Node) -> [ProjectChild<Node>]
    /// The space the item takes on disk.
    func bytes(of node: Node) -> Int64
}

struct DiskProjectSource: ProjectTreeSource {
    func children(of path: String) -> [ProjectChild<String>] {
        (DirectoryReader.list(path: path) ?? []).compactMap { entry in
            guard entry.kind == .file || entry.kind == .directory else { return nil }
            return ProjectChild(name: entry.name, kind: entry.kind,
                                modified: Date(timeIntervalSince1970: TimeInterval(entry.modified)),
                                node: DiskScanner.join(path, entry.name))
        }
    }

    func bytes(of path: String) -> Int64 {
        DiskUsage.allocatedSize(atPath: path)
    }
}

struct TreeProjectSource: ProjectTreeSource {
    let tree: ScanTree

    func children(of node: ScanTree.Index) -> [ProjectChild<ScanTree.Index>] {
        tree.children(node).compactMap { child in
            guard !tree.flags(child).contains(.removed) else { return nil }
            let kind = tree.kind(child)
            guard kind == .file || kind == .directory || kind == .package else { return nil }
            return ProjectChild(name: tree.name(child), kind: kind, modified: tree.modifiedDate(child), node: child)
        }
    }

    func bytes(of node: ScanTree.Index) -> Int64 {
        tree.size(node)
    }
}
