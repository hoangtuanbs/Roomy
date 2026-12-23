import Foundation
import RoomyCore

/// Where RoomyDisk finds the home folder and keeps its settings, scan cache and cleanup history. These are the
/// real places, except in the flow test (`RoomyDisk --flow-test <sandbox>`), which moves every one of them into its
/// sandbox, so a test run changes nothing else on the Mac.
enum AppEnvironment {
    /// The flow test's sandbox, with links resolved. Nil in normal use. A sandbox that is not inside $TMPDIR or
    /// $RUNNER_TEMP stops the app before anything runs.
    static let flowSandbox: String? = readFlowSandbox()
    static var isFlowTest: Bool { flowSandbox != nil }

    /// The home folder the features look in: the real one, or `<sandbox>/home` in the flow test.
    static let home: String = flowSandbox.map { $0 + "/home" } ?? NSHomeDirectory()
    /// The flow test's own settings, so the real ones are never touched. It removes them when it ends.
    static let flowDefaultsSuite = "io.github.hoangtuanbs.Roomy.flow-test"
    static let defaults: UserDefaults = makeDefaults()
    /// The version of the running app, such as "0.2.0". Read from the app bundle; "0" when it has none (a bare
    /// `swift run`).
    static let appVersion: String = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0"

    /// The safety rules. In the flow test they block everything outside the sandbox too.
    static let policy = SafetyPolicy(homePath: home, confinedTo: flowSandbox)
    static let history: CleanupHistory? = flowSandbox.map {
        CleanupHistory(fileURL: URL(fileURLWithPath: $0 + "/state/cleanup-history.jsonl"))
    } ?? .standard
    static let scanCache: ScanCache = flowSandbox.map { ScanCache(directory: $0 + "/state/Scans") }
        ?? .standard(bundleID: Bundle.main.bundleIdentifier ?? "io.github.hoangtuanbs.Roomy")
    /// The mounted drives the sidebar lists. The flow test answers with made-up drives (`flowVolumeSource`), so it
    /// never reads the real ones, and it gives a stalled drive half a second rather than three.
    static let volumeLister = VolumeLister(source: flowSandbox == nil ? SystemVolumeSource() : flowVolumeSource,
                                           responseTimeout: flowSandbox == nil ? 3 : 0.5)
    static let flowVolumeSource = FakeVolumeSource(
        records: [
            MountRecord(path: "/", device: "/dev/disk3s1s1", fileSystem: "apfs", totalBytes: 500_000_000_000, freeBytes: 120_000_000_000),
            MountRecord(path: "/Volumes/Flow Backup", device: "/dev/disk5s2", fileSystem: "apfs",
                        totalBytes: 2_000_000_000, freeBytes: 1_200_000_000),
            MountRecord(path: "/Volumes/Flow NAS", device: "//flow@nas.local/share", fileSystem: "smbfs", isLocal: false,
                        totalBytes: 4_000_000_000, freeBytes: 2_000_000_000),
        ],
        properties: [
            "/": VolumeProperties(name: "Macintosh HD", isInternal: true, isRemovable: false, isEjectable: false,
                                  freeBytesForImportantUsage: 130_000_000_000),
            "/Volumes/Flow Backup": VolumeProperties(name: "Flow Backup", isInternal: false, isRemovable: false,
                                                     isEjectable: true, freeBytesForImportantUsage: 1_200_000_000),
        ],
        unresponsive: ["/Volumes/Flow NAS"]
    )
    /// Where the size history of each scan is kept, one record a day, for Space Changes. The flow test keeps it in
    /// its sandbox, the screen tour in a temporary folder, and the app in Application Support.
    static let scanHistory = ScanHistoryStore(directory: historyDirectory)
    private static var historyDirectory: String {
        if let flowSandbox { return flowSandbox + "/state/History" }
        if isScreenTour { return NSTemporaryDirectory() + "RoomyTour/History" }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("Roomy/History").path
    }
    /// The daily disk usage of every local volume, for Usage History. The flow test keeps it in its sandbox, the screen
    /// tour in a temporary folder (seeded with made-up history), and the app in Application Support.
    static let usageHistoryStore: UsageHistoryStore = {
        if let flowSandbox { return UsageHistoryStore(fileURL: URL(fileURLWithPath: flowSandbox + "/state/usage-history.json")) }
        if isScreenTour { return UsageHistoryStore(fileURL: URL(fileURLWithPath: NSTemporaryDirectory() + "RoomyTour/usage-history.json")) }
        return .standard
    }()
    /// Reads the volumes whose use is recorded. The flow test reads its made-up drives, with made-up UUIDs.
    static let usageSource: any VolumeUsageSource = flowSandbox == nil
        ? SystemVolumeUsageSource(lister: volumeLister)
        : SystemVolumeUsageSource(lister: volumeLister, uuid: { "FLOW-" + $0 }, capacity: { _ in nil })
    /// The list of files Cloud Backup moved to a cloud folder.
    static let cloudBackupManifest: BackupManifest = flowSandbox.map {
        BackupManifest(fileURL: URL(fileURLWithPath: $0 + "/state/cloud-backup.json"))
    } ?? .standard
    /// The folder limits. The flow test and the screen tour keep them away from the real settings.
    static let folderLimitStore: FolderLimitStore = {
        if let flowSandbox { return FolderLimitStore(fileURL: URL(fileURLWithPath: flowSandbox + "/state/folder-limits.json")) }
        if isScreenTour {
            return FolderLimitStore(fileURL: URL(fileURLWithPath: NSTemporaryDirectory() + "RoomyTour/folder-limits.json"))
        }
        return .standard
    }()
    /// The Auto Clean rules and the record of their runs. The flow test and the screen tour keep them away from the real
    /// settings.
    static let autoCleanStore: AutoCleanStore = {
        if let flowSandbox { return AutoCleanStore(fileURL: URL(fileURLWithPath: flowSandbox + "/state/auto-clean.json")) }
        if isScreenTour { return AutoCleanStore(fileURL: URL(fileURLWithPath: NSTemporaryDirectory() + "RoomyTour/auto-clean.json")) }
        return .standard
    }()
    static let autoCleanLog: AutoCleanLog = {
        if let flowSandbox { return AutoCleanLog(fileURL: URL(fileURLWithPath: flowSandbox + "/state/auto-clean-log.json")) }
        if isScreenTour { return AutoCleanLog(fileURL: URL(fileURLWithPath: NSTemporaryDirectory() + "RoomyTour/auto-clean-log.json")) }
        return .standard
    }()
    /// The crash reports the person chose to keep. The flow test and the screen tour keep them away from the real ones.
    static let crashReportStore: CrashReportStore = {
        if let flowSandbox { return CrashReportStore(directory: URL(fileURLWithPath: flowSandbox + "/state/Crash Reports")) }
        if isScreenTour { return CrashReportStore(directory: URL(fileURLWithPath: NSTemporaryDirectory() + "RoomyTour/Crash Reports")) }
        return .standard
    }()
    /// The screen tour runs with the same fake tools as the flow test, so it never runs Docker, Xcode or Homebrew.
    static let isScreenTour = CommandLine.arguments.contains("--tour")

    /// Held for the whole flow test or screen tour. When another app or a system dialog stays in front, macOS treats
    /// RoomyDisk as a background app and slows its timers and work (App Nap), and the checks' time limits then fail
    /// for reasons that have nothing to do with the app.
    nonisolated(unsafe) private static var checkActivity: NSObjectProtocol?
    static func keepCheckRunsAtFullSpeed() {
        guard checkActivity == nil else { return }
        checkActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical, .idleSystemSleepDisabled], reason: "RoomyDisk flow test or screen tour")
    }
    /// The background check the launch agent starts (`RoomyDisk --background-check`): no window, one check, then quit.
    static let isBackgroundCheck = CommandLine.arguments.contains("--background-check")
    /// True in the flow test and the screen tour: the developer tools are fakes there.
    static let usesFakeTools = flowSandbox != nil || isScreenTour
    /// Runs Docker, Xcode and Homebrew for Developer Space. The flow test and the tour answer from a made-up setup
    /// (see `flowToolRunner`), so no real tool runs there.
    static let toolRunner: any ToolRunning = flowToolRunner ?? SystemToolRunner()
    /// The fake tools of the flow test and the screen tour, with the replies they expect. Nil in normal use.
    static let flowToolRunner: FakeToolRunner? = usesFakeTools ? FakeToolRunner(replies: fakeToolReplies) : nil
    /// Docker's current context in the fake setup, and the socket it points at inside the fake home folder.
    static let fakeDockerContext = "desktop-linux"
    static let fakeDockerSocket = "unix://" + home + "/.docker/run/docker.sock"
    static let fakeToolReplies: [String: Command.Output] = [
        "docker context show": FakeToolRunner.reply(fakeDockerContext + "\n"),
        "docker context inspect \(fakeDockerContext) --format {{.Endpoints.docker.Host}}": FakeToolRunner.reply(fakeDockerSocket + "\n"),
        "docker --context \(fakeDockerContext) system df --format {{json .}}": FakeToolRunner.reply("""
            {"Type":"Images","TotalCount":"5","Active":"2","Size":"3.2GB","Reclaimable":"2.1GB (65%)"}
            {"Type":"Containers","TotalCount":"3","Active":"1","Size":"120MB","Reclaimable":"80MB (66%)"}
            {"Type":"Local Volumes","TotalCount":"4","Active":"2","Size":"900MB","Reclaimable":"450MB (50%)"}
            {"Type":"Build Cache","TotalCount":"22","Active":"0","Size":"1.4GB","Reclaimable":"1.4GB"}
            """),
        "docker --context \(fakeDockerContext) image prune -a -f": FakeToolRunner.reply("Deleted Images:\n\nTotal reclaimed space: 2.1GB\n"),
        "xcrun --find simctl": FakeToolRunner.reply("/Applications/Xcode.app/Contents/Developer/usr/bin/simctl\n"),
        "xcrun simctl list devices unavailable -j": FakeToolRunner.reply("""
            {"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-17-0":[{"name":"iPhone 14","udid":"0F1E2D3C-FLOW-0001","isAvailable":false}]}}
            """),
        "xcrun simctl runtime list -j": FakeToolRunner.reply("{}"),
        "brew cleanup --prune=all --dry-run": FakeToolRunner.reply("""
            Would remove: /Users/flow/Library/Caches/Homebrew/downloads/old-tool--1.2.tar.gz (1 files, 46.5MB)
            ==> This operation would free approximately 46.5MB of disk space.
            """),
    ]
    /// Checks for the tools' installed files in the flow test: only the fake tools' paths exist there.
    static let flowToolPaths: Set<String> = [
        "/usr/bin/xcrun", "/Library/Developer/CommandLineTools", "/usr/local/bin/docker", "/opt/homebrew/bin/brew",
    ]
    /// Whether a command-line tool is installed; the flow test and the tour report only their fake tools as installed.
    static let toolExists: @Sendable (String) -> Bool = { path in
        usesFakeTools ? flowToolPaths.contains(path) : ToolLocator.defaultExists(path)
    }
    /// Where the selected developer folder link points. The fake setup has none.
    static let xcodeSelectLinkTarget: @Sendable (String) -> String? = { path in
        usesFakeTools ? nil : try? FileManager.default.destinationOfSymbolicLink(atPath: path)
    }
    /// Whether a file or folder exists, for the developer tools' folders. The flow test knows only its fake ones.
    static let pathExists: @Sendable (String) -> Bool = { path in
        usesFakeTools ? flowToolPaths.contains(path) : FileManager.default.fileExists(atPath: path)
    }

    /// Where the Uninstaller looks for apps; nil for the usual app folders.
    static let appFolders: [String]? = flowSandbox.map { _ in [home + "/Applications"] }

    /// The folder Space Hunters checks for installed music apps: `/Applications`, or the sandbox's Applications.
    static let applicationsFolder: String = flowSandbox.map { _ in home + "/Applications" } ?? "/Applications"
    /// Where Space Hunters measures sound libraries. The flow test measures a made-up GarageBand in its sandbox.
    static let soundLibraryLocations: [SoundLibraryApp: [String]] = flowSandbox == nil
        ? SoundLibraryInspector.defaultLocations
        : [.garageBand: [sharedLibrary + "/Application Support/GarageBand"]]
    /// The size and age limits for Big videos. The flow test lowers the screen recording limit so its small fake
    /// recording qualifies.
    static let videoThresholds: BigVideoFinder.Thresholds = {
        var thresholds = BigVideoFinder.Thresholds()
        if flowSandbox != nil { thresholds.screenRecordingBytes = 1_000_000 }
        return thresholds
    }()

    /// The folder with the shared LaunchAgents and LaunchDaemons: `/Library`, or `<sandbox>/system/Library`.
    static let sharedLibrary: String = flowSandbox.map { $0 + "/system/Library" } ?? "/Library"
    /// Asks launchd about jobs. The flow test uses a stand-in, so launchctl is never run there.
    static let launchControl: any LaunchControlling = flowSandbox == nil
        ? SystemLaunchControl() : RecordingLaunchControl(loaded: ["io.github.roomy.flowagent"])

    /// Reads installer receipts. The flow test uses a made-up package in its sandbox, so pkgutil is never run there.
    static let packageDatabase: any PackageDatabase = flowSandbox.map { sandbox in
        StaticPackageDatabase([(PackageInfo(id: "io.github.roomy.flowpkg", version: "2.0", volume: sandbox + "/system"), [
            "Applications", "Applications/Flow Tool.app", "Applications/Flow Tool.app/Contents", "Library",
            "Library/Application Support", "Library/Application Support/FlowTool",
            "Library/Application Support/FlowTool/engine.bin", "usr", "usr/local", "usr/local/bin", "usr/local/bin/flowtool",
        ])])
    } ?? SystemPackageDatabase()
    /// Checks code signatures. The flow test's made-up apps are not signed.
    static let signatureChecker: any SignatureChecking = flowSandbox == nil
        ? SystemSignatureChecker() : FixedSignatureChecker(.unsigned)

    /// Downloads app update feeds. The flow test answers from a made-up feed, so it never goes to the network.
    static let appcastFetcher: any AppcastFetching = flowSandbox == nil
        ? URLSessionAppcastFetcher() : FixedAppcastFetcher([flowFeedURL: Data(flowFeed.utf8)])
    static let flowFeedURL = "https://updates.example.invalid/feedy/appcast.xml"
    static let flowFeed = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
          <channel>
            <item>
              <title>Feedy 1.2</title>
              <sparkle:releaseNotesLink>https://updates.example.invalid/feedy/1.2.html</sparkle:releaseNotesLink>
              <enclosure url="https://updates.example.invalid/feedy/Feedy-1.2.zip" sparkle:version="120"
                         sparkle:shortVersionString="1.2" length="1000" type="application/octet-stream"/>
            </item>
            <item>
              <title>Feedy 1.1</title>
              <enclosure url="https://updates.example.invalid/feedy/Feedy-1.1.zip" sparkle:version="110"
                         sparkle:shortVersionString="1.1" length="1000" type="application/octet-stream"/>
            </item>
          </channel>
        </rss>
        """

    /// Moves items to the Trash under these rules, and notes each clean in the history.
    static func cleanupService(_ tool: CleanupTool) -> CleanupService {
        // The Uninstaller hands what the Trash refuses (apps installed by an administrator, protected app
        // containers) to Finder, which asks for a password once for all of them. Never in the flow test or the screen tour.
        CleanupService(policy: policy, history: history, tool: tool,
                       fallback: tool == .uninstaller && !usesFakeTools ? FinderTrasher() : nil)
    }

    private static func readFlowSandbox() -> String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--flow-test") else { return nil }
        guard i + 1 < args.count else { refuse("--flow-test needs a sandbox folder") }
        do {
            let folders = FlowSandbox.temporaryFolders(environment: ProcessInfo.processInfo.environment)
            return try FlowSandbox.check(args[i + 1], temporaryFolders: folders)
        } catch {
            refuse("\(error)")
        }
    }

    private static func makeDefaults() -> UserDefaults {
        guard isFlowTest else { return .standard }
        guard let suite = UserDefaults(suiteName: flowDefaultsSuite) else { refuse("could not open its own settings") }
        return suite
    }

    private static func refuse(_ reason: String) -> Never {
        print("flow: refusing to run: \(reason)")
        fflush(stdout)
        exit(2)
    }
}
