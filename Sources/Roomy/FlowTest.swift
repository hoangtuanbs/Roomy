import AppKit
import ApplicationServices
import RoomyCore
import SwiftUI

/// Developer option for CI: `RoomyDisk --flow-test <sandbox>` runs the app's main flows end to end on the real
/// models and sheets, the way the buttons do, and prints `flow: PASS <name>` or `flow: FAIL <name>: <reason>` for
/// each. It quits with status 1 when any failed. `--flow-only <name>,<name>` runs only those scenarios.
///
/// Everything it changes is inside the sandbox, which must lie inside $TMPDIR or $RUNNER_TEMP (see
/// `AppEnvironment`): the features look in `<sandbox>/home` instead of the home folder, the safety rules block
/// everything outside the sandbox, settings go to a separate defaults suite, and the scan cache and cleanup history
/// to `<sandbox>/state`. What it moves to the Trash goes there through `CleanupService`; at the end each item is
/// moved back into `<sandbox>/put-back`. The Trash is never emptied.
@MainActor
final class FlowTest {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    let model: AppModel
    let sandbox: String
    let home: String
    let state: String
    let only: Set<String>?
    private var trashed: [(original: String, trash: String)] = []
    private var passed = 0
    private var failed = 0

    private static var current: FlowTest?
    nonisolated static let timeLimit: TimeInterval = 280

    static func start(model: AppModel) {
        guard let sandbox = AppEnvironment.flowSandbox else { return }
        setvbuf(stdout, nil, _IOLBF, 0)
        AppEnvironment.keepCheckRunsAtFullSpeed()
        let test = FlowTest(model: model, sandbox: sandbox)
        current = test
        watchClock()
        watchMainThread()
        Task { @MainActor in await test.runAll() }
    }

    init(model: AppModel, sandbox: String) {
        self.model = model
        self.sandbox = sandbox
        home = AppEnvironment.home
        state = sandbox + "/state"
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--flow-only"), i + 1 < args.count {
            only = Set(args[i + 1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        } else {
            only = nil
        }
    }

    // MARK: Running

    private func runAll() async {
        say("flow: sandbox \(sandbox), home \(home), language \(Bundle.main.preferredLocalizations.first ?? "?")")
        do {
            try prepare()
        } catch {
            say("flow: FAIL setup: \(error)")
            finish()
            return
        }
        try? await Task.sleep(for: .seconds(1.5))
        NSApplication.shared.activate(ignoringOtherApps: true)
        try? await Task.sleep(for: .seconds(0.5))
        if !NSApplication.shared.isActive { say("flow: note \(Self.focusState())") }

        await run("scan") { try await self.scanScenario() }
        await run("accessibility") { try await self.accessibilityScenario() }
        await run("stuck-cloud-drive") { try await self.stuckCloudScenario() }
        await run("scan-cache") { try await self.scanCacheScenario() }
        await run("clones") { try await self.clonesScenario() }
        await run("quick-rescan") { try await self.quickRescanScenario() }
        await run("blocked-path") { try self.blockedPathScenario() }
        await run("what-is-this") { try await self.explainScenario() }
        await run("review-and-clean") { try await self.reviewScenario() }
        await run("compress-and-clean") { try await self.compressScenario() }
        await run("shrink-videos") { try await self.shrinkVideosScenario() }
        await run("space-hunters") { try await self.spaceHuntersScenario() }
        await run("system-data") { try await self.systemDataScenario() }
        await run("duplicates") { try await self.duplicatesScenario() }
        await run("duplicate-folders") { try await self.duplicateFoldersScenario() }
        await run("uninstaller") { try await self.uninstallerScenario() }
        await run("removed-app-leftovers") { try await self.orphansScenario() }
        await run("login-items") { try await self.loginItemsScenario() }
        await run("installers") { try await self.installersScenario() }
        await run("unused-languages") { try await self.languagesScenario() }
        await run("finder-service") { try await self.finderServiceScenario() }
        await run("app-updates") { try await self.appUpdatesScenario() }
        await run("smart-clean") { try await self.smartCleanScenario() }
        await run("cloud-space") { try await self.cloudSpaceScenario() }
        await run("google-drive") { try await self.googleDriveScenario() }
        await run("cloud-backup") { try await self.cloudBackupScenario() }
        await run("folder-limits") { try await self.folderLimitsScenario() }
        await run("auto-clean") { try await self.autoCleanScenario() }
        await run("space-changes") { try await self.spaceChangesScenario() }
        await run("drives") { try await self.drivesScenario() }
        await run("growth-alerts") { try await self.growthAlertsScenario() }
        await run("background-check") { try await self.backgroundCheckScenario() }
        await run("developer-space") { try await self.developerSpaceScenario() }
        await run("automatic-check") { try await self.automaticCheckScenario() }
        await run("quick-clean") { try await self.quickCleanScenario() }
        await run("shortcuts") { try await self.shortcutsScenario() }
        await run("space-freed-history") { try await self.historyScenario() }
        await run("usage-history") { try await self.usageHistoryScenario() }
        await run("disk-health") { try await self.diskHealthScenario() }
        await run("free-purgeable") { try await self.freePurgeableScenario() }
        await run("csv-export") { try await self.csvScenario() }
        await run("find-in-scan") { try await self.findInScanScenario() }
        await run("space-report") { try await self.spaceReportScenario() }
        await run("notification-route") { try await self.notificationScenario() }
        await run("settings") { try await self.settingsScenario() }
        await run("welcome") { try await self.welcomeScenario() }
        await run("whats-new") { try await self.whatsNewScenario() }
        await run("crash-reports") { try await self.crashReportsScenario() }
        await run("media-and-messages") { try await self.mediaAndMessagesScenario() }
        await run("localization") { try await self.localizationScenario() }
        finish()
    }

    private func run(_ name: String, _ body: () async throws -> Void) async {
        if let only, !only.contains(name) { return }
        let start = Date()
        Self.setStep(name)
        do {
            try await body()
            passed += 1
            say(String(format: "flow: PASS %@ (%.1f s)", name, Date().timeIntervalSince(start)))
        } catch {
            failed += 1
            say("flow: FAIL \(name): \(error)")
        }
        Self.setStep("closing the sheets after \(name)")
        await closeSheets()
    }

    /// Moves what went to the Trash back into the sandbox, drops the test's settings, and quits.
    private func finish() {
        let back = sandbox + "/put-back"
        try? FileManager.default.createDirectory(atPath: back, withIntermediateDirectories: true)
        var returned = 0
        for (i, item) in trashed.enumerated() where FileManager.default.fileExists(atPath: item.trash) {
            let name = "\(i + 1)-" + (item.original as NSString).lastPathComponent
            if (try? FileManager.default.moveItem(atPath: item.trash, toPath: back + "/" + name)) != nil { returned += 1 }
        }
        stuckRelease.signal()
        say("flow: moved \(returned) of \(trashed.count) trashed items back into the sandbox")
        AppEnvironment.defaults.removePersistentDomain(forName: AppEnvironment.flowDefaultsSuite)
        say("flow: \(passed) passed, \(failed) failed")
        exit(failed > 0 ? 1 : 0)
    }

    /// Stops a run that hangs, from a thread of its own so a blocked main thread is caught too.
    private static func watchClock() {
        let thread = Thread {
            Thread.sleep(forTimeInterval: timeLimit)
            print("flow: FAIL time-limit: the flow test did not finish within \(Int(timeLimit)) s, during \(step()); "
                  + mainThreadState())
            fflush(stdout)
            // Asked after the line above is out, in case the window server itself is what does not answer.
            print("flow: note at the time limit, \(screenState())")
            fflush(stdout)
            exit(1)
        }
        thread.start()
    }

    // MARK: Finding out what holds a run up

    /// What the run is doing, for the messages of the watchers, which run on threads of their own.
    nonisolated(unsafe) private static var currentStep = "starting"
    /// When the main thread last answered the heartbeat.
    nonisolated(unsafe) private static var lastBeat = Date()
    nonisolated private static let stateLock = NSLock()

    private static func setStep(_ step: String) {
        stateLock.withLock { currentStep = step }
    }

    nonisolated private static func step() -> String {
        stateLock.withLock { currentStep }
    }

    nonisolated private static func mainThreadState() -> String {
        let quiet = Date().timeIntervalSince(stateLock.withLock { lastBeat })
        return quiet < 3 ? "the main thread answers" : String(format: "the main thread has not answered for %.0f s", quiet)
    }

    /// A heartbeat on the main thread, and a thread that says when it stops: a step that waits on the main thread (a
    /// system dialog, a call into another app that does not return) holds up every check, and their own time limits
    /// cannot fire, so the run would otherwise only end at the overall time limit without saying where it stood.
    private static func watchMainThread() {
        mainPThread = pthread_self()
        let beat = DispatchSource.makeTimerSource(queue: .main)
        beat.schedule(deadline: .now(), repeating: 1)
        beat.setEventHandler { stateLock.withLock { lastBeat = Date() } }
        beat.resume()
        heartbeat = beat
        let thread = Thread {
            var reported = false
            while true {
                Thread.sleep(forTimeInterval: 2)
                let quiet = Date().timeIntervalSince(stateLock.withLock { lastBeat })
                if quiet >= 10, !reported {
                    reported = true
                    print("flow: note the main thread has not answered for \(Int(quiet)) s, during \(step()); \(screenState())")
                    fflush(stdout)
                    printMainThreadSample()
                } else if quiet < 3, reported {
                    reported = false
                    print("flow: note the main thread answers again, during \(step())")
                    fflush(stdout)
                }
            }
        }
        thread.start()
    }
    nonisolated(unsafe) private static var heartbeat: DispatchSourceTimer?

    /// The main thread, noted when the watchdog starts, so another thread can ask it for its backtrace.
    nonisolated(unsafe) private static var mainPThread: pthread_t?

    /// Asks the main thread, with a signal, to print its own call stack. The names are Swift's mangled ones
    /// (`swift demangle` reads them). Only the flow test does this, and only while the main thread is stuck.
    nonisolated private static func printMainThreadBacktrace() {
        guard let main = mainPThread else { return }
        signal(SIGUSR2) { _ in
            // No allocation in here: the main thread may be stuck holding the allocator's lock.
            withUnsafeTemporaryAllocation(of: UnsafeMutableRawPointer?.self, capacity: 64) { frames in
                let count = backtrace(frames.baseAddress, 64)
                let header: StaticString = "flow: backtrace of the main thread\n"
                _ = Darwin.write(1, header.utf8Start, header.utf8CodeUnitCount)
                backtrace_symbols_fd(frames.baseAddress, count, 1)
            }
        }
        fflush(stdout)
        pthread_kill(main, SIGUSR2)
        Thread.sleep(forTimeInterval: 0.5)
        fflush(stdout)
    }

    /// What the main thread is doing while it doesn't answer: a 2-second `sample` of this app (the tool that ships with
    /// macOS, which may look at its own user's processes), cut down to the main thread's busiest calls.
    nonisolated private static func printMainThreadSample() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        let report = FileManager.default.temporaryDirectory.appendingPathComponent("flow-sample-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: report) }
        process.arguments = [String(ProcessInfo.processInfo.processIdentifier), "2", "-mayDie", "-file", report.path]
        let errors = Pipe()
        process.standardOutput = errors
        process.standardError = errors
        do { try process.run() } catch {
            print("flow: note could not sample the main thread: \(error.localizedDescription)")
            printMainThreadBacktrace()
            return
        }
        let errorText = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let data = (try? Data(contentsOf: report)) ?? Data()
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        // The call graph lists each thread; the main thread's block starts at its "com.apple.main-thread" line and
        // ends at the next thread.
        guard let start = lines.firstIndex(where: { $0.contains("com.apple.main-thread") }) else {
            let why = errorText.split(separator: "\n").prefix(3).joined(separator: " / ")
            print("flow: note sample gave no main thread (status \(process.terminationStatus)): \(why.prefix(300))")
            printMainThreadBacktrace()
            return
        }
        var block: [Substring] = []
        for line in lines[(start + 1)...] {
            if line.contains("Thread_") || line.trimmingCharacters(in: .whitespaces).isEmpty { break }
            block.append(line)
        }
        // The graph runs from the outermost call inwards, busiest branch first, so its busiest path is the opening run
        // of lines that each sit deeper than the one before. The end of that run says where the main thread waits.
        func depth(_ line: Substring) -> Int { line.firstIndex(where: \.isNumber).map { line.distance(from: line.startIndex, to: $0) } ?? 0 }
        var path: [Substring] = []
        for line in block {
            if let last = path.last, depth(line) <= depth(last) { break }
            path.append(line)
        }
        let shown = path.count > 45 ? Array(path.prefix(5)) + ["…"] + Array(path.suffix(40)) : path
        for line in shown {
            print("flow: sample \(line.trimmingCharacters(in: .whitespaces).prefix(220))")
        }
        fflush(stdout)
    }

    /// The windows of other apps on screen, such as a permission prompt or a Finder dialog in front of RoomyDisk.
    /// Only the apps' names are read, which needs no screen recording permission.
    nonisolated static func screenState() -> String {
        let me = ProcessInfo.processInfo.processIdentifier
        let ignored: Set<String> = ["Window Server", "Dock", "Wallpaper", "Control Center", "SystemUIServer",
                                    "Notification Center", "Spotlight", "TextInputMenuAgent", "Menubar"]
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        var owners: [String] = []
        let menuBar = Int(CGWindowLevelForKey(.statusWindow))
        for window in windows {
            guard (window[kCGWindowOwnerPID as String] as? Int32) != me,
                  // Other apps' menu bar icons are always there.
                  (window[kCGWindowLayer as String] as? Int) != menuBar,
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let owner = window[kCGWindowOwnerName as String] as? String, !ignored.contains(owner),
                  !owners.contains(owner) else { continue }
            owners.append(owner)
        }
        return owners.isEmpty ? "no other app has a window on screen" : "on screen: " + owners.joined(separator: ", ")
    }

    // MARK: The sandbox

    /// Checks the files the workflow made and adds the fake home's Library: junk, a keychain, an app with leftovers,
    /// an iPhone backup and cloud folders. Only inside the sandbox.
    private func prepare() throws {
        let fm = FileManager.default
        // The workflow's files are needed by the full run; a run of a few scenarios (such as the language check) may
        // come after one that moved them.
        for file in ["Movies/holiday.mov", "Downloads/holiday copy.mov", "Projects/app/build.dmg", "Projects/app/notes.txt",
                     "Pictures/beach.jpg", "Pictures/beach small.jpg"] where only == nil && !fm.fileExists(atPath: home + "/" + file) {
            throw Failure("the workflow did not make \(home)/\(file)")
        }
        try fm.createDirectory(atPath: state, withIntermediateDirectories: true)
        let defaults = AppEnvironment.defaults
        defaults.removePersistentDomain(forName: AppEnvironment.flowDefaultsSuite)
        // No notices or permission prompts during the run.
        defaults.set(false, forKey: AutoCheckSettings.notifyKey)
        defaults.set(false, forKey: LowSpaceNotifier.enabledKey)

        try makeJunk()
        try write("Library/Developer/Xcode/Archives/2026-01-01/Flow.xcarchive/Info.plist", bytes: 150_000, fill: 3)
        try write("Library/Keychains/login.keychain-db", bytes: 12_000, fill: 4)

        let app = "Applications/Flow Sample.app/Contents"
        try writePlist(app + "/Info.plist", ["CFBundleIdentifier": Self.appID, "CFBundleName": "Flow Sample",
                                             "CFBundleExecutable": "FlowSample", "CFBundlePackageType": "APPL",
                                             "CFBundleShortVersionString": "1.0"])
        try write(app + "/MacOS/FlowSample", bytes: 60_000, fill: 5)
        try write("Library/Application Support/\(Self.appID)/data.bin", bytes: 90_000, fill: 6)
        try writePlist("Library/Preferences/\(Self.appID).plist", ["flow": true])
        try write("Library/Saved Application State/\(Self.appID).savedState/windows.plist", bytes: 3_000, fill: 7)

        // An app that was dragged to the Trash, and what it left: one item named by its identifier, one by its name,
        // and an item of some other app that is not installed.
        try writePlist(".Trash/Gone App.app/Contents/Info.plist", ["CFBundleIdentifier": Self.goneID, "CFBundleName": "Gone App",
                                                                   "CFBundlePackageType": "APPL"])
        try write("Library/Application Support/\(Self.goneID)/data.bin", bytes: 70_000, fill: 12)
        try write("Library/Application Support/Gone App/cache.bin", bytes: 30_000, fill: 13)
        try writePlist("Library/Preferences/io.github.roomy.unknowntool.plist", ["flow": true])

        // Launch agents: one of yours that can be turned off, one that claims to be Apple's, and a daemon for all users.
        try writePlist("Library/LaunchAgents/\(Self.agentLabel).plist", ["Label": Self.agentLabel,
                                                                        "ProgramArguments": ["/usr/bin/true"], "RunAtLoad": true])
        try writePlist("Library/LaunchAgents/com.apple.flowtest.plist", ["Label": "com.apple.flowtest", "Program": "/usr/bin/true"])
        try writeSandbox("system/Library/LaunchDaemons/io.github.roomy.flowdaemon.plist",
                         ["Label": "io.github.roomy.flowdaemon", "Program": "/usr/bin/true", "KeepAlive": true])

        // What the made-up installer package of the removed "Flow Tool" left (see AppEnvironment.packageDatabase).
        try writeSandboxFile("system/Library/Application Support/FlowTool/engine.bin", bytes: 50_000)
        try writeSandboxFile("system/usr/local/bin/flowtool", bytes: 25_000)
        // An app with translations for languages nobody here uses.
        let poly = "Applications/Polyglot.app/Contents"
        try writePlist(poly + "/Info.plist", ["CFBundleIdentifier": "io.github.roomy.polyglot", "CFBundleName": "Polyglot",
                                              "CFBundlePackageType": "APPL", "CFBundleDevelopmentRegion": "en"])
        for language in ["en", "Base", "de", "ja"] {
            try write(poly + "/Resources/\(language).lproj/Localizable.strings", bytes: 8_000, fill: 14)
        }

        // Apps for Updates: one with a newer version in its feed, one already up to date, one whose feed cannot be
        // reached, and one from the App Store.
        for (name, build, feed) in [("Feedy", "100", AppEnvironment.flowFeedURL), ("Fresh", "120", AppEnvironment.flowFeedURL),
                                    ("Lost", "1", "https://updates.example.invalid/lost/appcast.xml")] {
            try writePlist("Applications/\(name).app/Contents/Info.plist", [
                "CFBundleIdentifier": "io.github.roomy.\(name.lowercased())", "CFBundleName": name, "CFBundlePackageType": "APPL",
                "CFBundleShortVersionString": "1.0", "CFBundleVersion": build, "SUFeedURL": feed,
            ])
        }
        try writePlist("Applications/Storey.app/Contents/Info.plist", ["CFBundleIdentifier": "io.github.roomy.storey",
                                                                       "CFBundleName": "Storey", "CFBundlePackageType": "APPL"])
        try write("Applications/Storey.app/Contents/_MASReceipt/receipt", bytes: 2_000, fill: 16)

        let backup = "Library/Application Support/MobileSync/Backup/00008110-00FLOWTEST0001"
        try writePlist(backup + "/Info.plist", ["Device Name": "Flow iPhone", "Product Type": "iPhone15,2",
                                                "Product Version": "17.5",
                                                "Last Backup Date": Date().addingTimeInterval(-200 * 86_400)])
        try writePlist(backup + "/Manifest.plist", ["IsEncrypted": false])
        try write(backup + "/00/0011223344", bytes: 400_000, fill: 8)

        try write("Library/CloudStorage/Dropbox/Documents/report.pdf", bytes: 40_000, fill: 9)
        // A Google Drive folder whose app "is not running": reading it waits until the test ends.
        try write("Library/CloudStorage/\(Self.stuckDrive)/My Drive/plan.txt", bytes: 20_000, fill: 11)
        FolderReader.standard = .withStuckFolders([stuckDrivePath], timeout: 1.5, release: stuckRelease)
        try write("Library/Mobile Documents/com~apple~CloudDocs/Notes/note.txt", bytes: 20_000, fill: 10)
    }

    static let appID = "io.github.roomy.flowsample"
    static let goneID = "io.github.roomy.goneapp"
    static let agentLabel = "io.github.roomy.flowagent"
    static let stuckDrive = "GoogleDrive-flow@example.com"
    private var stuckDrivePath: String { home + "/Library/CloudStorage/" + Self.stuckDrive }
    /// Lets the stuck Google Drive reads finish when the test ends.
    private let stuckRelease = DispatchSemaphore(value: 0)
    private var cachePath: String { home + "/Library/Caches/com.example.flowcache" }
    private var logPath: String { home + "/Library/Logs/FlowExample" }
    private var archivePath: String { home + "/Library/Developer/Xcode/Archives/2026-01-01/Flow.xcarchive" }
    private var keychainPath: String { home + "/Library/Keychains" }

    /// App caches and logs, made again before each scenario that cleans them.
    private func makeJunk() throws {
        try write("Library/Caches/com.example.flowcache/cache.db", bytes: 300_000, fill: 1)
        try write("Library/Logs/FlowExample/flow.log", bytes: 200_000, fill: 2)
    }

    private func write(_ relative: String, bytes: Int, fill: UInt8) throws {
        let path = try sandboxed(home + "/" + relative)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try Data(repeating: fill, count: bytes).write(to: URL(fileURLWithPath: path))
    }

    private func writePlist(_ relative: String, _ values: [String: Any]) throws {
        let path = try sandboxed(home + "/" + relative)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
        try data.write(to: URL(fileURLWithPath: path))
    }

    /// A plist at a path inside the sandbox but outside its home.
    private func writeSandbox(_ relative: String, _ values: [String: Any]) throws {
        let path = try sandboxed(sandbox + "/" + relative)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
        try data.write(to: URL(fileURLWithPath: path))
    }

    private func writeSandboxFile(_ relative: String, bytes: Int) throws {
        let path = try sandboxed(sandbox + "/" + relative)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try Data(repeating: 15, count: bytes).write(to: URL(fileURLWithPath: path))
    }

    private func sandboxed(_ path: String) throws -> String {
        guard isInSandbox(path) else { throw Failure("\(path) is outside the sandbox") }
        return path
    }

    private func isInSandbox(_ path: String) -> Bool {
        Self.resolved(path).hasPrefix(Self.resolved(sandbox) + "/")
    }

    /// The path with its links resolved and any /private prefix dropped, so /var/... and /private/var/... compare equal
    /// whether or not the path exists yet.
    static func resolved(_ path: String) -> String {
        var canonical = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if canonical.hasPrefix("/private/") { canonical.removeFirst("/private".count) }
        return canonical
    }

    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    // MARK: Checks

    private func expect(_ condition: Bool, _ message: @autoclosure () -> String) throws {
        if !condition { throw Failure(message()) }
    }

    private func waitUntil(_ what: String, limit: Double = 60, _ done: () -> Bool) async throws {
        let start = Date()
        while !done() {
            if Date().timeIntervalSince(start) > limit {
                throw Failure("timed out after \(Int(limit)) s waiting for \(what) (\(Self.focusState()); \(Self.screenState()))")
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Which app has the screen's focus. On the CI Mac a system dialog (such as a permission prompt) can stay in front
    /// of every window: RoomyDisk then never becomes the active app, sheets open late and its work runs at low
    /// priority, so a timeout says so.
    static func focusState() -> String {
        let front = NSWorkspace.shared.frontmostApplication
        let name = front?.localizedName ?? front?.bundleIdentifier ?? "none"
        return NSApplication.shared.isActive ? "RoomyDisk is the active app" : "RoomyDisk is not the active app; in front: \(name)"
    }

    /// Checks that each moved item left the sandbox for the Trash, and notes it to be put back at the end.
    private func checkTrashed(_ results: [CleanupResult]) throws {
        for result in results {
            try expect(result.succeeded, "\(result.path) was not moved: \(result.error ?? "?")")
            try checkTrashed(result.path, trash: result.trashedTo)
        }
    }

    private func checkTrashed(_ path: String, trash: String?) throws {
        try expect(isInSandbox(path), "\(path) is outside the sandbox")
        try expect(!exists(path), "\(path) is still there")
        guard let trash else { throw Failure("no Trash location for \(path)") }
        try expect(!isInSandbox(trash) && exists(trash), "\(path) is not in the Trash (\(trash))")
        trashed.append((path, trash))
    }

    private var tree: ScanTree {
        get throws {
            guard let tree = model.tree else { throw Failure("there is no scan") }
            return tree
        }
    }

    private func node(_ path: String) throws -> ScanTree.Index {
        guard let node = try tree.index(ofPath: path) else { throw Failure("\(path) is not in the scan") }
        return node
    }

    private func isRemoved(_ path: String) throws -> Bool {
        guard let node = try tree.index(ofPath: path) else { return true }
        return try tree.flags(node).contains(.removed)
    }

    // MARK: Windows and sheets

    /// The main window: SwiftUI names the windows of the "main" group "main-…".
    private var mainWindow: NSWindow? {
        NSApp.windows.first { $0.isVisible && $0.canBecomeMain && $0.identifier?.rawValue.hasPrefix("main") == true }
    }

    private func expectSheet(_ name: String) async throws {
        try await waitUntil("the \(name) sheet to open", limit: 10) { mainWindow?.attachedSheet != nil }
    }

    private func closeSheets() async {
        model.showReview = false
        if model.showCompress { model.closeCompress() }
        model.shrinkVideos.cancel()
        try? await waitUntil("Shrink Videos to stop", limit: 30) { !model.shrinkVideos.isWorking }
        model.shrinkVideos.close()
        model.showSmartClean = false
        model.showDuplicates = false
        model.showUninstaller = false
        model.showSpaceHunters = false
        model.showCloudSpace = false
        model.showCloudBackup = false
        model.showFolderLimits = false
        model.showSpaceChanges = false
        model.showDeveloperSpace = false
        model.showDiskHealth = false
        model.diskOverview.showSystemData = false
        model.showHistory = false
        model.showUsageHistory = false
        model.showExplain = false
        model.showOnboarding = false
        model.showWhatsNew = false
        let start = Date()
        while mainWindow?.attachedSheet != nil && Date().timeIntervalSince(start) < 5 {
            try? await Task.sleep(for: .milliseconds(100))
        }
        try? await Task.sleep(for: .milliseconds(400))
    }

    // MARK: Scenarios

    /// Crash reports: off by default, so a payload from macOS keeps nothing; turned on, its crash is kept once with
    /// the user name hidden, one notice is posted, the window and the Settings tab open, and deleting empties the
    /// folder. MetricKit is never asked in the flow test: the payload is handed to the model directly.
    private func crashReportsScenario() async throws {
        let reports = CrashReportsModel.shared
        let payload = Data("""
            {"crashDiagnostics": [{"diagnosticMetaData": {"appVersion": "0.2.0", "appBuildVersion": "130", "exceptionType": 1,
              "signal": 11, "osVersion": "macOS 15.2 (24C101)", "virtualMemoryRegionInfo": "\(home)/Library/x"},
              "callStackTree": {"callStacks": [{"threadAttributed": true,
                "callStackRootFrames": [{"binaryName": "RoomyDisk", "offsetIntoBinaryTextSegment": 4096}]}]}}]}
            """.utf8)
        try expect(!CrashReportsModel.isEnabled, "crash reports are on before the person turned them on")
        try expect(reports.receive(payloads: [payload]).isEmpty && reports.store.load().isEmpty, "a report was kept while they are off")

        reports.setEnabled(true)
        defer { reports.setEnabled(false) }
        let noticesBefore = Notices.recorded.count
        let added = reports.receive(payloads: [payload])
        try expect(added.count == 1, "\(added.count) reports were kept, not 1")
        try expect(added.first?.summary == "Crash: EXC_BAD_ACCESS (SIGSEGV)", "the summary is \(added.first?.summary ?? "nil")")
        try expect(!(added.first?.text.contains(home) ?? true), "the report shows the home folder path")
        try expect(reports.receive(payloads: [payload]).isEmpty, "the same report was kept twice")
        try await waitUntil("the crash notice", limit: 5) { Notices.recorded.count > noticesBefore }
        try expect(Notices.recorded.last == CrashReportsModel.noticeIdentifier, "the notice is \(Notices.recorded.last ?? "none")")

        MainWindow.openAction?(id: CrashReportsModel.windowID)
        var window: NSWindow?
        try await waitUntil("the Crash Reports window", limit: 10) {
            window = NSApp.windows.first { $0.isVisible && $0.title == String(localized: "Crash Reports") }
            return window != nil
        }
        window?.close()

        AppEnvironment.defaults.set(AlertSettingsView.Tab.privacy.rawValue, forKey: AlertSettingsView.tabKey)
        let settings = try await openSettings()
        try? await Task.sleep(for: .milliseconds(800))
        try expect(settings.isVisible, "the Settings window closed on the Privacy tab")
        settings.close()
        AppEnvironment.defaults.set(AlertSettingsView.Tab.general.rawValue, forKey: AlertSettingsView.tabKey)

        reports.deleteAll()
        try expect(reports.reports.isEmpty && reports.store.load().isEmpty, "Delete All left reports behind")
    }

    /// What's new: after an update (lastSeenVersion is an older version) the sheet opens once with the notes of the
    /// version it is updated to, closing it records that version as seen, and the next launch shows nothing. The
    /// Help menu item opens it again on request, after the first sheet has closed. The build's own version may have
    /// no notes, so the update is checked as 0.2.0, which has them.
    private func whatsNewScenario() async throws {
        let defaults = AppEnvironment.defaults
        let updated = "0.2.0"
        model.showOnboarding = false
        defaults.set("0.1.2", forKey: AppModel.lastSeenVersionKey)
        model.presentWhatsNewAtLaunch(current: updated)
        try expect(model.showWhatsNew, "What's new did not open after an update to \(updated)")
        try expect(model.whatsNewEntry == ReleaseNotes.entry(for: updated),
                   "What's new shows \(model.whatsNewEntry?.version ?? "nothing"), not \(updated)")
        try await expectSheet("What's new")
        model.showWhatsNew = false
        try await waitUntil("What's new to close", limit: 10) { mainWindow?.attachedSheet == nil }
        try expect(defaults.string(forKey: AppModel.lastSeenVersionKey) == updated,
                   "lastSeenVersion is \(defaults.string(forKey: AppModel.lastSeenVersionKey) ?? "unset"), not \(updated)")

        model.presentWhatsNewAtLaunch(current: updated)
        try expect(!model.showWhatsNew, "What's new opened again on the next launch")

        // The Help menu item shows the notes of the running build, or the newest notes when it has none.
        model.openWhatsNew()
        let fallback = ReleaseNotes.entry(for: AppEnvironment.appVersion) ?? ReleaseNotes.newest
        try expect(model.showWhatsNew && model.whatsNewEntry == fallback,
                   "the Help menu item did not open the notes of \(AppEnvironment.appVersion)")
        try await expectSheet("What's new")
        model.showWhatsNew = false
        try await waitUntil("What's new to close", limit: 10) { mainWindow?.attachedSheet == nil }
        model.openWhatsNew()
        try expect(model.showWhatsNew, "the Help menu item did not open What's new again after it closed")
        model.showWhatsNew = false
        try await waitUntil("What's new to close", limit: 10) { mainWindow?.attachedSheet == nil }
        try expect(defaults.string(forKey: AppModel.lastSeenVersionKey) == updated, "the Help menu item changed lastSeenVersion")
    }

    /// The first-launch welcome: it opens on its first page while welcomeSeen is unset, its pages move through the
    /// model, and Start scanning closes it, marks it seen and starts no second scan. A relaunch before the welcome
    /// is finished comes back on the Full Disk Access page it reached.
    private func welcomeScenario() async throws {
        let defaults = AppEnvironment.defaults
        try await waitUntil("the What's new sheet to close", limit: 10) { mainWindow?.attachedSheet == nil }
        defaults.removeObject(forKey: OnboardingModel.welcomeSeenKey)
        defaults.removeObject(forKey: OnboardingModel.dismissedKey)
        defaults.removeObject(forKey: OnboardingModel.reachedAccessKey)
        let onboarding = model.onboarding
        model.presentOnboardingAtLaunch()
        try expect(model.showOnboarding, "the welcome did not open on the first launch")
        try expect(onboarding.mode == .firstRun && onboarding.page == .welcome,
                   "the welcome opened at \(onboarding.page), in \(onboarding.mode)")
        try expect(onboarding.pageNumber == 1, "the welcome shows page \(onboarding.pageNumber)")
        try await expectSheet("welcome")

        onboarding.next()
        try expect(onboarding.page == .safety && onboarding.movingForward, "after Continue the page is \(onboarding.page)")
        onboarding.next()
        try expect(onboarding.page == .access, "the third page is \(onboarding.page)")
        onboarding.next()
        try expect(onboarding.page == .access, "moving past the last page changed it to \(onboarding.page)")
        onboarding.back()
        try expect(onboarding.page == .safety && !onboarding.movingForward, "Back went to \(onboarding.page)")
        onboarding.go(to: .access)
        try expect(onboarding.page == .access && onboarding.pageNumber == 3, "go(to:) left the page at \(onboarding.page)")
        try expect(!defaults.bool(forKey: OnboardingModel.welcomeSeenKey), "welcomeSeen was set before the welcome closed")
        try expect(defaults.bool(forKey: OnboardingModel.reachedAccessKey), "reaching the access page was not recorded")

        // A relaunch before the welcome closes opens it on the access page again.
        model.presentOnboardingAtLaunch()
        try expect(onboarding.mode == .firstRun && onboarding.page == .access,
                   "a relaunch opened the welcome on \(onboarding.page) in \(onboarding.mode)")

        // Start scanning closes the welcome. A scan that already finished is not run again.
        let phase = model.state.phase
        model.startScanningFromWelcome()
        try expect(!model.showOnboarding, "the welcome is still open after Start scanning")
        try expect(defaults.bool(forKey: OnboardingModel.welcomeSeenKey), "welcomeSeen is not set after the welcome closed")
        if phase == 2 {
            try expect(model.state.phase == 2, "Start scanning started a second scan")
        }
        try await waitUntil("the welcome sheet to close", limit: 10) { mainWindow?.attachedSheet == nil }

        // Later launches open only the Full Disk Access page.
        model.presentOnboardingAtLaunch()
        try expect(onboarding.mode == .accessOnly && onboarding.page == .access,
                   "a later launch opened \(onboarding.page) in \(onboarding.mode)")
        model.showOnboarding = false
        try await waitUntil("the welcome sheet to close", limit: 10) { mainWindow?.attachedSheet == nil }
    }

    /// Scans the fake home and checks the totals against the disk and the biggest files.
    private func scanScenario() async throws {
        model.scan(path: home, useCache: false)
        try await waitUntil("the scan", limit: 60) { if case .ready = model.state { return !model.isRefreshing }; return false }
        let tree = try self.tree
        try expect(tree.rootPath == home, "the scan is of \(tree.rootPath)")
        let measured = Self.allocatedBytes(under: home)
        let scanned = tree.size(ScanTree.root)
        try expect(abs(scanned - measured) <= 2 * 1_048_576, "the scan found \(scanned) bytes, the disk says \(measured)")
        try expect(scanned >= 76 * 1_048_576, "the scan found only \(scanned) bytes")
        let names = model.biggestFiles.prefix(3).map { tree.name($0) }
        try expect(Set(names.prefix(2)) == ["holiday.mov", "holiday copy.mov"] && names.last == "build.dmg",
                   "the biggest files are \(names)")
        model.tab = .files
        try expect(model.filteredBiggestFiles.first.map { tree.name($0) }?.hasPrefix("holiday") == true,
                   "the Biggest Files list starts with \(model.filteredBiggestFiles.first.map { tree.name($0) } ?? "nothing")")
        model.tab = .folders
        let folders = Set(model.visibleChildren.map { tree.name($0) })
        try expect(folders.isSuperset(of: ["Movies", "Downloads", "Projects", "Pictures", "Library", "Applications"]),
                   "the folder list is \(folders.sorted())")
    }

    /// VoiceOver can use the main window: the big top folders of the treemap are elements with their name and size,
    /// the map is labelled, and Smart Clean is findable by its title.
    private func accessibilityScenario() async throws {
        guard let window = mainWindow else { throw Failure("no main window") }
        // SwiftUI builds a window's accessibility tree when an assistive technology first reads the app through the
        // Accessibility API, so the test reads it the same way before walking the window's elements.
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute as CFString, &windows)
        try await waitUntil("the treemap to expose its folders", limit: 20) {
            Self.accessibilityLabels(in: window).contains { $0.hasPrefix("Movies, ") }
        }
        let labels = Self.accessibilityLabels(in: window)
        // A tile reads its name, size and share; the folder's name elsewhere in the window is not a tile.
        let movies = labels.first { $0.hasPrefix("Movies, ") } ?? ""
        try expect(movies.contains("of this folder") && movies.contains(where: \.isNumber),
                   "the treemap element for Movies reads \"\(movies)\"")
        let map = String(localized: "Map")
        try expect(labels.contains(map), "the map is not labelled \"\(map)\"")
        let smartClean = String(localized: "Smart Clean")
        try expect(Self.findElement(role: .button, title: smartClean, in: window) != nil,
                   "no \"\(smartClean)\" button is findable by its title")
    }

    /// Every accessibility label in a window's tree, breadth first, up to a fixed number of elements.
    private static func accessibilityLabels(in window: NSWindow, limit: Int = 8_000) -> [String] {
        var queue: [Any] = [window]
        var labels: [String] = []
        var seen = 0
        var next = 0
        while next < queue.count && seen < limit {
            let element = queue[next] as AnyObject
            next += 1
            seen += 1
            if let label = (element.accessibilityLabel?() ?? nil), !label.isEmpty { labels.append(label) }
            queue.append(contentsOf: (element.accessibilityChildren?() ?? nil) ?? [])
        }
        return labels
    }

    /// A cloud drive whose app does not answer is shown as not available, and neither a scan nor Cloud Space waits
    /// for it.
    private func stuckCloudScenario() async throws {
        if model.tree?.rootPath != home {
            model.scan(path: home, useCache: false)
            try await waitUntil("the scan", limit: 30) { if case .ready = model.state { return !model.isRefreshing }; return false }
        }
        let drive = try node(stuckDrivePath)
        let scan = try tree
        try expect(scan.flags(drive).contains(.unavailable), "the stuck drive has flags \(scan.flags(drive).rawValue)")
        try expect(scan.children(drive).isEmpty && scan.size(drive) <= 4096, "the stuck drive was counted")
        let note = CloudGuard.unavailableNote(for: stuckDrivePath)
        try expect(note.contains("Google Drive"), "the note reads \(note)")
        let start = Date()
        model.scan(path: home, useCache: false)
        try await waitUntil("the second scan", limit: 20) { if case .ready = model.state { return !model.isRefreshing }; return false }
        try expect(Date().timeIntervalSince(start) < 15, "the second scan took \(Int(Date().timeIntervalSince(start))) s")
    }

    /// The scan is cached in the sandbox, read back the same, and shown from the cache on the next scan.
    private func scanCacheScenario() async throws {
        let cache = model.scanCache
        try expect(isInSandbox(cache.directory), "the scan cache is at \(cache.directory)")
        let file = cache.filePath(forRoot: home)
        try await waitUntil("the scan cache file", limit: 10) { exists(file) }
        guard let snapshot = cache.load(root: home) else { throw Failure("the cached scan could not be read") }
        let size = try tree.size(ScanTree.root)
        try expect(snapshot.sizes.first == size, "the cache says \(snapshot.sizes.first ?? 0) bytes, the scan \(size)")
        try expect(AppEnvironment.defaults.string(forKey: "lastScanPath") == home, "the last scanned folder was not kept")
        try expect(UserDefaults.standard.string(forKey: "lastScanPath") != home, "the real settings were changed")

        model.scan(path: home)
        var shownFromCache = false
        try await waitUntil("the scan from the cache", limit: 60) {
            if model.tree != nil && model.isRefreshing { shownFromCache = true }
            if case .ready = model.state { return !model.isRefreshing }
            return false
        }
        say("flow: note scan-cache: cached results were \(shownFromCache ? "" : "not ")seen before the fresh scan finished")
        let rescanned = try tree.size(ScanTree.root)
        try expect(rescanned == size, "the new scan found \(rescanned) bytes, not \(size)")
    }

    /// A clone of the film made with clonefile() counts once: rescanning its folder adds only the clone's own space,
    /// the clone is marked and says what it shares, and the review warns about it. The clone is removed again after.
    private func clonesScenario() async throws {
        let original = home + "/Movies/holiday.mov"
        let clone = try sandboxed(home + "/Movies/holiday clone.mov")
        defer { try? FileManager.default.removeItem(atPath: clone) }
        guard Darwin.clonefile(original, clone, 0) == 0 else {
            say("flow: note clones: this disk cannot clone files (errno \(errno)), skipped")
            return
        }
        let movies = try node(home + "/Movies")
        let before = try tree.size(ScanTree.root)
        model.rescanSubtree(movies)
        try await waitUntil("the rescan of Movies", limit: 30) { model.rescanningNode == nil }
        let tree = try self.tree
        let copy = try node(clone)
        let film = try node(original)
        try expect(tree.flags(copy).contains(.clone) && tree.flags(film).contains(.clone),
                   "the clones are not marked: \(tree.flags(copy)) \(tree.flags(film))")
        let after = tree.size(ScanTree.root)
        try expect(after - before < 1_048_576, "the clone added \(after - before) bytes to the total")
        try expect(tree.cloneSiblingCount(copy) == 1, "the clone has \(tree.cloneSiblingCount(copy)) siblings")
        let note = SpaceNotes.clone(copy, in: tree)
        try expect(note.contains("1"), "the clone says \(note)")
        try expect(model.warnings(for: copy).contains { $0.contains("clone") }, "the review gives no clone warning")

        try FileManager.default.removeItem(atPath: clone)
        model.rescanSubtree(movies)
        try await waitUntil("the second rescan of Movies", limit: 30) { model.rescanningNode == nil }
        let film2 = try node(original)
        let last = try self.tree
        try expect(!last.flags(film2).contains(.clone), "the film is still a clone after its clone went")
        let total = last.size(ScanTree.root)
        try expect(total == before, "the total is \(total), not \(before)")
    }

    /// Rescan after files were added, changed and removed reads only what changed (FSEvents), and comes out the same
    /// as a full scan each time. Everything it makes is in the sandbox and removed again.
    private func quickRescanScenario() async throws {
        let fm = FileManager.default
        let folder = try sandboxed(home + "/Quick")
        let note = try sandboxed(home + "/Movies/notes.txt")
        defer {
            try? fm.removeItem(atPath: folder)
            try? fm.removeItem(atPath: note)
        }
        try write("Quick/a.bin", bytes: 2_000_000, fill: 21)
        try write("Quick/sub/b.bin", bytes: 1_200_000, fill: 22)
        try write("Movies/notes.txt", bytes: 50_000, fill: 23)
        try await quickRescan("new files")
        try await expectSameAsFullScan()

        try Data(repeating: 24, count: 3_000_000).write(to: URL(fileURLWithPath: folder + "/a.bin"))
        try fm.removeItem(atPath: folder + "/sub/b.bin")
        try write("Quick/sub/deeper/c.bin", bytes: 700_000, fill: 25)
        try fm.removeItem(atPath: note)
        try await quickRescan("changed files")
        try await expectSameAsFullScan()

        try fm.removeItem(atPath: folder)
        try await quickRescan("a removed folder")
        try await expectSameAsFullScan()
        try expect(try tree.index(ofPath: folder) == nil, "the removed folder is still in the scan")
    }

    /// Presses Rescan and checks that it was a quick one.
    private func quickRescan(_ what: String) async throws {
        // FSEvents writes its history a moment after the change.
        try? await Task.sleep(for: .seconds(1.5))
        let start = Date()
        model.rescan()
        try await waitUntil("the rescan after \(what)", limit: 60) {
            if case .ready = model.state { return !model.isRefreshing }
            return false
        }
        guard case .quick(let report)? = model.lastRefresh else {
            throw Failure("the rescan after \(what) was not quick: \(String(describing: model.lastRefresh))")
        }
        say(String(format: "flow: note quick-rescan: %@ took %.2f s, %ld folders listed, %ld scanned", what,
                   Date().timeIntervalSince(start), report.listedFolders, report.scannedFolders))
    }

    /// The shown scan has the same items, sizes and totals as a full scan of the home folder now.
    private func expectSameAsFullScan() async throws {
        let quick = try tree
        let full = try await DiskScanner().scan(root: home)
        try expect(quick.size(ScanTree.root) == full.size(ScanTree.root),
                   "the quick rescan found \(quick.size(ScanTree.root)) bytes, a full scan \(full.size(ScanTree.root))")
        try expect(quick.fileCount(ScanTree.root) == full.fileCount(ScanTree.root),
                   "the quick rescan counts \(quick.fileCount(ScanTree.root)) files, a full scan \(full.fileCount(ScanTree.root))")
        var fullPaths = Set<String>()
        for i in 0..<ScanTree.Index(full.count) where !full.flags(i).contains(.removed) {
            let path = full.path(of: i)
            fullPaths.insert(path)
            guard let j = quick.index(ofPath: path) else { throw Failure("\(path) is missing after the quick rescan") }
            try expect(quick.size(j) == full.size(i) && quick.kind(j) == full.kind(i),
                       "\(path) is \(quick.size(j)) bytes after the quick rescan, \(full.size(i)) in a full scan")
        }
        var stack: [ScanTree.Index] = [ScanTree.root]
        while let n = stack.popLast() {
            let path = quick.path(of: n)
            try expect(fullPaths.contains(path), "\(path) is in the quick rescan but not on disk")
            stack.append(contentsOf: quick.children(n))
        }
    }

    /// "Free Purgeable Space" with the pretend releaser the flow test always gets: free space before and after are
    /// measured and the result is shown. macOS is never asked to free anything here.
    private func freePurgeableScenario() async throws {
        let disk = model.diskOverview
        guard let rehearsal = disk.releaser as? RehearsalReleaser else {
            throw Failure("the flow test is not using the pretend releaser: \(type(of: disk.releaser))")
        }
        model.refreshDiskOverview()
        try await waitUntil("the disk overview", limit: 10) { disk.space != nil }
        disk.freePurgeable(scanned: model.scannedBytes)
        try expect(disk.purge.isRunning, "it did not start: \(disk.purge)")
        try await waitUntil("free purgeable space", limit: 30) { !disk.purge.isRunning }
        guard case .done(let outcome) = disk.purge else { throw Failure("it ended as \(disk.purge)") }
        try expect(rehearsal.requests == 1, "the releaser was asked \(rehearsal.requests) times")
        let freed = outcome.freedBytes
        try expect(abs(freed - rehearsal.amount) < 200_000_000, "it measured \(freed) bytes freed, not about \(rehearsal.amount)")
        disk.dismissPurgeResult()
        try expect(disk.purge == .idle, "the result did not close")
    }

    /// The home folder and a keychain cannot go to the tray or the Trash, and the reason is said.
    private func blockedPathScenario() throws {
        let keychains = try node(keychainPath)
        let reason = String(localized: "Keychains hold your passwords.")
        try expect(model.verdict(for: keychains) == .blocked(reason), "the keychain verdict is \(model.verdict(for: keychains))")
        try expect(!model.addToTray(keychains), "the keychains folder went into the tray")
        try expect(model.trayNotice?.contains(reason) == true, "the tray says \(model.trayNotice ?? "nothing")")
        model.toggleBasket(keychains)
        try expect(model.basket.isEmpty, "the tick box added the keychains folder")
        let rootVerdict = model.verdict(for: ScanTree.root)
        try expect(rootVerdict == .blocked(String(localized: "This is your home folder.")), "the home folder verdict is \(rootVerdict)")

        let service = AppEnvironment.cleanupService(.review)
        let report = service.execute(service.plan(paths: [keychainPath], sizeOf: { _ in 0 }))
        try expect(report.failed.first?.error == reason, "CleanupService said \(report.results)")
        try expect(exists(keychainPath + "/login.keychain-db"), "the keychain is gone")
        // The flow test's rules block anything outside the sandbox. The file does not exist; nothing is touched.
        let outside = NSHomeDirectory() + "/RoomyDisk flow test \(UUID().uuidString)"
        let refused = service.execute(service.plan(paths: [outside], sizeOf: { _ in 0 }))
        try expect(refused.failed.first?.error == SafetyPolicy.outsideConfinement, "a path outside the sandbox got \(refused.results)")
    }

    /// Tick a file, open Review and Clean, and move it: it goes to the Trash and leaves the scan.
    private func reviewScenario() async throws {
        let path = home + "/Projects/app/build.dmg"
        let item = try node(path)
        let tree = try self.tree
        let bytes = tree.size(item)
        let before = tree.size(ScanTree.root)
        model.toggleBasket(item)
        try expect(model.basket == [item] && model.basketBytes == bytes, "the tray holds \(model.basket.count) items")
        model.showReview = true
        try await expectSheet("Review and Clean")
        model.performCleanup()
        try await waitUntil("the clean", limit: 30) { !model.isCleaning }
        guard let report = model.lastReport else { throw Failure("no report") }
        try expect(report.results.map(\.path) == [path], "the clean moved \(report.results.map(\.path))")
        try checkTrashed(report.results)
        try expect(try isRemoved(path), "build.dmg is still in the scan")
        try expect(tree.size(ScanTree.root) == before - bytes, "the scan total is \(tree.size(ScanTree.root)), expected \(before - bytes)")
        try expect(!model.biggestFiles.contains(item), "build.dmg is still among the biggest files")
        try expect(model.basket.isEmpty, "the tray was not emptied")
        let history = AppEnvironment.history?.load() ?? []
        try expect(history.last?.results.map(\.path) == [path], "the cleanup history in the sandbox does not have the clean")
    }

    /// Compress a file from the sheet: the zip is made next to it and the original goes to the Trash.
    private func compressScenario() async throws {
        let path = home + "/Projects/app/notes.txt"
        let item = try node(path)
        try expect(model.canCompress(item), "notes.txt cannot be compressed")
        model.startCompress(item)
        try expect(model.showCompress && model.compressTargets == [item], "the Compress sheet was not set up")
        try await expectSheet("Compress")
        model.performCompress()
        try await waitUntil("the compression", limit: 60) { !model.isCompressing && model.compressResults != nil }
        guard let result = model.compressResults?.first, model.compressResults?.count == 1 else { throw Failure("no result") }
        try expect(result.succeeded, "compressing failed: \(result.error ?? "?")")
        guard let archive = result.archivePath else { throw Failure("no archive") }
        try expect(archive == path + ".zip" && exists(archive), "the archive is at \(archive)")
        try expect(result.archiveBytes < result.originalBytes, "the archive is not smaller")
        try checkTrashed(path, trash: result.trashedTo)
        try expect(try isRemoved(path), "notes.txt is still in the scan")
        try expect(try tree.index(ofPath: archive) != nil, "the archive is not in the scan")
        model.closeCompress()
    }

    /// Shrink Videos on a fixture movie of its own: the sheet reads it, re-encodes it in HEVC, and the smaller file
    /// keeps the name and modification date while the original goes to the Trash (as "flow-shrink (original).mov").
    /// Nothing is left beside it or in the journal, and Space Freed notes the shrink.
    private func shrinkVideosScenario() async throws {
        let path = DiskScanner.standardize(try sandboxed(home + "/Movies/Shrink Fixture/flow-shrink.mov"))
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try await SampleMovie.write(to: path, seconds: 2)
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: path)
        let before = Self.fileSize(path)

        let shrink = model.shrinkVideos
        shrink.open(paths: [path], from: .main)
        try await expectSheet("Shrink Videos")
        try await waitUntil("the videos to be read", limit: 20) { shrink.phase == .ready }
        try expect(shrink.shrinkableRows.map(\.id) == [path],
                   "shrinkable: \(shrink.shrinkableRows.map(\.id)), skipped: \(shrink.rows.map { $0.candidate.skip(for: shrink.quality)?.message ?? "-" })")
        try expect(shrink.estimatedSaving > 0, "no saving is estimated")
        shrink.quality = .sameSize
        shrink.start()
        // A two-second fixture encodes in a few seconds; a stall fails here instead of using up the time limit.
        try await waitUntil("the shrink", limit: 30) { shrink.phase == .finished }
        guard let result = shrink.results.first, shrink.results.count == 1 else { throw Failure("no result") }
        try expect(result.succeeded, "shrinking failed: \(result.message ?? "?")")
        guard let trash = result.trashedTo else { throw Failure("no Trash location for the original") }
        try expect(!isInSandbox(trash) && exists(trash), "the original is not in the Trash (\(trash))")
        trashed.append((path, trash))
        try expect(exists(path) && Self.fileSize(path) < before, "the video at \(path) is not smaller")
        let date = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
        try expect(date == modified, "the modification date is \(String(describing: date))")
        let info = await VideoInspector.info(path: path)
        try expect(info?.isHEVC == true, "the new video is \(info?.codec ?? "unreadable")")
        let folder = (path as NSString).deletingLastPathComponent
        let items = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        try expect(items == ["flow-shrink.mov"], "the folder holds \(items)")
        try expect(ShrinkVideosModel.journal.entries().isEmpty, "the shrink journal still has entries")
        let history = AppEnvironment.history?.load() ?? []
        try expect(history.last?.tool == .shrinkVideos && history.last?.results.map(\.path) == [path],
                   "the history does not have the shrink")
        shrink.close()
    }

    /// Old downloads, an old iPhone backup and two sizes of one picture. Nothing is removed.
    private func spaceHuntersScenario() async throws {
        let hunters = model.spaceHunters
        hunters.now = { Date().addingTimeInterval(120 * 86_400) }
        model.openSpaceHunters()
        try await expectSheet("Space Hunters")
        try await waitUntil("the hunt", limit: 150) { hunters.phase == .ready }
        try expect(hunters.backups.map(\.deviceName) == ["Flow iPhone"], "backups found: \(hunters.backups.map(\.deviceName))")
        try expect(hunters.downloads.contains { $0.path == home + "/Downloads/holiday copy.mov" },
                   "old downloads found: \(hunters.downloads.map(\.name))")
        let pictures = Set(["beach.jpg", "beach small.jpg"].map { home + "/Pictures/" + $0 })
        try expect(hunters.photoGroups.contains { Set($0.photos.map(\.path)) == pictures },
                   "similar photo groups: \(hunters.photoGroups.map { $0.photos.map(\.path) })")
        try expect(!hunters.selected.contains(home + "/Downloads/holiday copy.mov"), "an old download was ticked by itself")
        try expect(hunters.foundBytes > 0, "the hunt found nothing")
        hunters.now = { Date() }
    }

    /// What's in System Data: the sheet opens from the disk overview, every piece is measured within its time limit
    /// (nothing is removed), the sandbox's iPhone backup is found, and the pieces never add up to more than the bar.
    private func systemDataScenario() async throws {
        let disk = model.diskOverview
        model.refreshDiskOverview()
        try await waitUntil("the disk overview", limit: 10) { disk.space != nil }
        guard disk.isStartupDisk else {
            // The sandbox is on another disk (a runner's work disk): the breakdown is only offered for the startup disk.
            disk.openSystemData()
            try expect(!disk.showSystemData, "the breakdown opened for \(disk.volumePath ?? "nil"), not the startup disk")
            say("flow: note system-data: the sandbox is on \(disk.volumePath ?? "?"), so only the startup-disk check ran")
            return
        }
        disk.openSystemData()
        try await expectSheet("What's in System Data")
        let data = disk.systemData
        try await waitUntil("System Data to be measured", limit: 60) { data.phase == .ready }
        guard let breakdown = data.breakdown else { throw Failure("there is no breakdown") }
        let backups = breakdown.pieces.first { $0.kind == .deviceBackups }
        try expect((backups?.size.knownBytes ?? 0) > 0,
                   "the sandbox's iPhone backup was not measured: \(String(describing: backups?.size))")
        try expect(breakdown.explained <= breakdown.total && breakdown.unexplained >= 0,
                   "explained \(breakdown.explained), unexplained \(breakdown.unexplained) of \(breakdown.total)")
        let width = breakdown.segments.map(\.fraction).reduce(0, +)
        try expect(width <= 1.0001, "the bar's segments add up to \(width)")
        try expect(SystemDataKind.measured.allSatisfy { kind in breakdown.pieces.contains { $0.kind == kind } },
                   "pieces missing: \(SystemDataKind.measured.filter { kind in !breakdown.pieces.contains { $0.kind == kind } })")
    }

    /// Chat attachments, an old screen recording, a Photos library and a GarageBand library. Only the screen recording
    /// (ticked by default) and one chat file are moved; the chat files are not ticked by default, the libraries are
    /// only shown, and the safety rules refuse the library files and the Music folder even when ticked.
    private func mediaAndMessagesScenario() async throws {
        let hunters = model.spaceHunters
        let chat = home + "/Library/Messages/Attachments/ab/12/3F9C2B1A-6E0D/clip.mov"
        let whatsApp = home + "/Library/Group Containers/group.net.whatsapp.WhatsApp.shared/Message/Media/12345@s.whatsapp.net/3/video.mp4"
        let recording = home + "/Desktop/Screen Recording 2025-01-01 at 10.00.00.mov"
        let photoFile = home + "/Pictures/Photos Library.photoslibrary/originals/A/IMG_1.heic"
        let musicFile = home + "/Music/Music/Media.localized/x.m4a"
        try write("Library/Messages/Attachments/ab/12/3F9C2B1A-6E0D/clip.mov", bytes: 3_000_000, fill: 31)
        try write("Library/Group Containers/group.net.whatsapp.WhatsApp.shared/Message/Media/12345@s.whatsapp.net/3/video.mp4",
                  bytes: 3_000_000, fill: 32)
        try write("Desktop/Screen Recording 2025-01-01 at 10.00.00.mov", bytes: 3_000_000, fill: 33)
        try write("Pictures/Photos Library.photoslibrary/originals/A/IMG_1.heic", bytes: 1_500_000, fill: 34)
        try write("Music/Music/Media.localized/x.m4a", bytes: 1_000_000, fill: 35)
        // Messages' database. It is not a real database here, so the finder falls back to the folder, and it is small
        // enough not to be listed as an attachment.
        try write("Library/Messages/chat.db", bytes: 200_000, fill: 38)
        try write("Applications/GarageBand.app/Contents/Info.plist", bytes: 1_000, fill: 36)
        let loops = AppEnvironment.sharedLibrary + "/Application Support/GarageBand/Drum Kit.pkg"
        try FileManager.default.createDirectory(atPath: (loops as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try Data(repeating: 37, count: 3_000_000).write(to: URL(fileURLWithPath: loops))
        // Made 60 days ago, so the screen recording counts as old and is ticked.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60 * 86_400)],
                                              ofItemAtPath: recording)

        model.openSpaceHunters()
        try await expectSheet("Space Hunters")
        try await waitUntil("the hunt", limit: 150) { hunters.phase == .ready }

        let chatPaths = hunters.conversations.flatMap { $0.attachments.map(\.path) }
        try expect(chatPaths.contains(chat), "the Messages attachment was not found: \(chatPaths)")
        try expect(chatPaths.contains(whatsApp), "the WhatsApp attachment was not found: \(chatPaths)")
        try expect(!hunters.selected.contains(chat) && !hunters.selected.contains(whatsApp), "a chat file was ticked by itself")
        let recordings = hunters.videoGroups.first { $0.kind == .screenRecordings }?.items ?? []
        try expect(recordings.contains { $0.path == recording && $0.isPreselected }, "the screen recording is not preselected: \(recordings.map(\.name))")
        try expect(hunters.selected.contains(recording), "the old screen recording is not ticked")

        let library = home + "/Pictures/Photos Library.photoslibrary"
        try expect(hunters.photosLibraries.contains { $0.path == library && $0.isReadable }, "the Photos library is not listed: \(hunters.photosLibraries.map(\.path))")
        try expect(hunters.soundLibraries.contains { $0.app == .garageBand && $0.installedApp }, "the GarageBand library is not listed: \(hunters.soundLibraries.map(\.app))")
        try expect(hunters.removable(.libraries).isEmpty, "a library can be removed from Space Hunters")
        try expect(AppEnvironment.policy.verdict(for: photoFile).isBlocked, "a Photos library file is not blocked")
        try expect(AppEnvironment.policy.verdict(for: musicFile).isBlocked, "a Music file is not blocked")

        // Ticking a library file or a Music file does not make it removable, and a clean leaves it alone.
        hunters.toggle(photoFile)
        hunters.toggle(musicFile)
        hunters.toggle(chat)
        try expect(hunters.selectedCount == 2, "ticked items: \(hunters.selectedCount)")
        try conversationTicksAndTotalsAreRight(chat: chat)
        hunters.clean()
        try await waitUntil("the clean", limit: 30) { hunters.phase == .done }
        guard let report = hunters.report else { throw Failure("no report") }
        try expect(Set(report.results.map(\.path)) == [recording, chat], "moved: \(report.results.map(\.path))")
        try checkTrashed(report.results)
        try expect(exists(photoFile) && exists(musicFile), "a library or Music file was moved")
        try expect(exists(whatsApp), "an unticked WhatsApp file was moved")
        try protectedFilesAreRefused(photoFile: photoFile, musicFile: musicFile)
    }

    /// Protected files are refused by the cleanup service itself, even when they are sent to it directly: a file in a
    /// Photos library, a Music file, the Messages attachments folder and database, a Photos library behind a link, and
    /// a library whose name has other letter case.
    private func protectedFilesAreRefused(photoFile: String, musicFile: String) throws {
        let link = home + "/Desktop/link"
        try FileManager.default.createSymbolicLink(atPath: try sandboxed(link),
                                                   withDestinationPath: home + "/Pictures/Photos Library.photoslibrary/originals/A")
        let upper = home + "/Pictures/Upper.PhotosLibrary/originals/B/IMG_2.heic"
        try write("Pictures/Upper.PhotosLibrary/originals/B/IMG_2.heic", bytes: 1_000_000, fill: 39)
        let protected = [
            photoFile, musicFile, home + "/Library/Messages/Attachments", home + "/Library/Messages/chat.db",
            link + "/IMG_1.heic", upper,
        ]
        let service = AppEnvironment.cleanupService(.spaceHunters)
        let report = service.execute(service.plan(paths: protected, sizeOf: { _ in 1 }))
        try expect(report.results.count == protected.count, "the clean has \(report.results.count) results")
        try expect(report.succeeded.isEmpty, "protected files were moved: \(report.succeeded.map(\.path))")
        for path in protected {
            try expect(exists(path), "\(path) is gone")
        }
    }

    /// Chat files are ticked one conversation at a time, the chats card cannot tick them all, and the totals count each
    /// file once and leave the libraries out.
    private func conversationTicksAndTotalsAreRight(chat: String) throws {
        let hunters = model.spaceHunters
        let ticked = hunters.selected
        defer { hunters.selected = ticked }
        guard let conversation = hunters.conversations.first(where: { $0.attachments.contains { $0.path == chat } }) else {
            throw Failure("the conversation with the Messages attachment is not listed")
        }
        // The chats card has no whole-card tick: ticking or unticking it changes nothing.
        let beforeCard = hunters.selected
        hunters.setAll(.chats, selected: true)
        try expect(hunters.selected == beforeCard, "the chats card ticked Messages attachments")
        hunters.setAll(.chats, selected: false)
        try expect(hunters.selected == beforeCard, "the chats card unticked Messages attachments")

        hunters.setConversation(conversation, selected: true)
        try expect(hunters.conversationState(conversation) == .all, "the conversation's box is not ticked")
        try expect(conversation.attachments.allSatisfy { hunters.selected.contains($0.path) }, "not every file was ticked")
        hunters.setConversation(conversation, selected: false)
        try expect(hunters.conversationState(conversation) == .none, "the conversation's box is still ticked")

        let total = SpaceHuntersModel.Hunter.allCases.filter { $0 != .libraries }.reduce(Int64(0)) { $0 + hunters.foundBytes($1) }
        try expect(hunters.foundBytes == total, "the total includes the libraries")
        try expect(hunters.foundBytes(.videos) == hunters.freeableBytes(.videos), "the videos headline is not what the Trash frees")
        // Each ticked file counts once across the hunters.
        var sizes: [String: Int64] = [:]
        for hunter in SpaceHuntersModel.Hunter.allCases {
            for item in hunters.removable(hunter) where hunters.selected.contains(item.path) { sizes[item.path] = item.bytes }
        }
        try expect(hunters.selectedBytes == sizes.values.reduce(0, +), "the ticked total counts a file twice")
        try expect(hunters.selectedCount == sizes.count, "the ticked count counts a file twice")
    }

    /// Duplicates finds the two copies of the film, keeps one and moves the other.
    private func duplicatesScenario() async throws {
        let copies = Set([home + "/Movies/holiday.mov", home + "/Downloads/holiday copy.mov"])
        let duplicates = model.duplicates
        model.openDuplicates()
        try await expectSheet("Duplicates")
        try await waitUntil("the duplicate search", limit: 60) { duplicates.phase == .ready }
        try expect(duplicates.errorMessage == nil, "Duplicates failed: \(duplicates.errorMessage ?? "")")
        try expect(duplicates.groups.contains { Set($0.files.map(\.path)) == copies },
                   "groups: \(duplicates.groups.map { $0.files.map(\.path) })")
        let ticked = duplicates.selectedFiles.map(\.path)
        try expect(ticked.count == 1 && copies.contains(ticked[0]), "ticked: \(ticked)")
        duplicates.clean()
        try await waitUntil("the clean", limit: 30) { duplicates.phase == .done }
        guard let report = duplicates.report else { throw Failure("no report") }
        try expect(report.results.map(\.path) == ticked, "moved: \(report.results.map(\.path))")
        try checkTrashed(report.results)
        try expect(copies.filter(exists).count == 1, "\(copies.filter(exists).count) copies are left")
        try expect(try isRemoved(ticked[0]), "the moved copy is still in the scan")
    }

    /// Duplicates › Folders finds a folder and its copy (with a different .DS_Store), keeps the original, and moves
    /// the copy to the Trash after the check on disk. A folder that only shares a name is offered for review only.
    private func duplicateFoldersScenario() async throws {
        let base = try sandboxed(home + "/Folder Copies")
        defer { try? FileManager.default.removeItem(atPath: base) }
        for folder in ["Trip", "Trip copy"] {
            try write("Folder Copies/\(folder)/day1.raw", bytes: 700_000, fill: 21)
            try write("Folder Copies/\(folder)/day2/beach.raw", bytes: 500_000, fill: 22)
        }
        try write("Folder Copies/Trip/.DS_Store", bytes: 6_148, fill: 23)
        try write("Folder Copies/Trip copy/.DS_Store", bytes: 8_196, fill: 24)
        let original = base + "/Trip", copy = base + "/Trip copy"

        let duplicates = model.duplicates
        let folders = duplicates.folders
        // Runs before the folder is deleted (defers run last first), even when a check fails: no search is left
        // running, and the files side does not start one on the deleted folder.
        defer { duplicates.stopAndShowFiles() }
        model.openDuplicates()
        try await expectSheet("Duplicates")
        try await waitUntil("the file search", limit: 60) { !duplicates.isBusy }
        duplicates.mode = .folders
        duplicates.scan(tree: nil, folder: base)
        try await waitUntil("the folder search", limit: 60) { folders.phase == .ready }
        try expect(folders.errorMessage == nil, "Duplicate folders failed: \(folders.errorMessage ?? "")")
        try expect(folders.groups.count == 1 && Set(folders.groups[0].folders.map(\.path)) == [original, copy],
                   "groups: \(folders.groups.map { $0.folders.map(\.path) })")
        let pairs = folders.removablePairs
        let ticked = pairs.map { $0.copy.path }, kept = pairs.map { $0.original.path }
        try expect(ticked == [copy] && kept == [original], "ticked: \(ticked), kept: \(kept)")
        // The clean starts from the review, which closes as it starts.
        folders.showReview = true
        try? await Task.sleep(for: .milliseconds(500))
        folders.clean()
        try await waitUntil("the clean", limit: 30) { folders.phase == .done }
        guard let report = folders.report else { throw Failure("no report") }
        try expect(report.tool == .duplicates, "the clean is noted for \(String(describing: report.tool))")
        try expect(report.results.map(\.path) == [copy], "moved: \(report.results.map(\.path))")
        try checkTrashed(report.results)
        try expect(exists(original + "/day2/beach.raw"), "the kept folder is gone")
        try expect(folders.groups.isEmpty, "the cleaned group is still listed")
        try expect(!folders.showReview, "the review is still open")
    }

    /// The Uninstaller lists the fake app, finds its leftovers and moves them with the app.
    private func uninstallerScenario() async throws {
        let uninstaller = model.uninstaller
        let appPath = home + "/Applications/Flow Sample.app"
        model.openUninstaller()
        try await expectSheet("Uninstaller")
        try await waitUntil("the app list", limit: 60) { uninstaller.phase == .ready && uninstaller.measured.contains(appPath) }
        guard let app = uninstaller.apps.first(where: { $0.path == appPath }) else {
            throw Failure("the app list is \(uninstaller.apps.map(\.name))")
        }
        try expect(app.name == "Flow Sample" && app.bundleID == Self.appID, "the app reads as \(app.name), \(app.bundleID ?? "-")")
        uninstaller.select(app)
        try await waitUntil("the leftovers", limit: 30) { !uninstaller.isFindingLeftovers }
        let library = home + "/Library/"
        let expected = Set(["Application Support/\(Self.appID)", "Preferences/\(Self.appID).plist",
                            "Saved Application State/\(Self.appID).savedState"].map { library + $0 })
        let found = Set(uninstaller.leftovers.map(\.path))
        try expect(found == expected, "leftovers found: \(found.sorted())")
        try expect(uninstaller.ticked == expected.union([appPath]), "ticked: \(uninstaller.ticked.sorted())")
        uninstaller.uninstall()
        try await waitUntil("the uninstall", limit: 30) { uninstaller.phase == .done }
        guard let report = uninstaller.report else { throw Failure("no report") }
        try expect(uninstaller.appFailure == nil && uninstaller.errorMessage == nil,
                   "the uninstall failed: \(uninstaller.appFailure ?? uninstaller.errorMessage ?? "")")
        try expect(report.results.last?.path == appPath, "the app was not moved last")
        try checkTrashed(report.results)
        try expect(Set(report.results.map(\.path)) == expected.union([appPath]), "moved: \(report.results.map(\.path))")
        try expect(!uninstaller.apps.contains { $0.path == appPath }, "the app is still listed")
        uninstaller.showList()
    }

    /// Leftovers of removed apps: only the item named exactly by the app in the Trash starts ticked, and only it moves.
    private func orphansScenario() async throws {
        let uninstaller = model.uninstaller
        model.openUninstaller()
        try await expectSheet("Uninstaller")
        try await waitUntil("the app list", limit: 60) { uninstaller.phase == .ready }
        uninstaller.showOrphans()
        try await waitUntil("the leftovers of removed apps", limit: 60) { uninstaller.orphansLoaded && !uninstaller.isFindingOrphans }
        let library = home + "/Library/"
        let sure = library + "Application Support/\(Self.goneID)"
        let byName = library + "Application Support/Gone App"
        let unknown = library + "Preferences/io.github.roomy.unknowntool.plist"
        guard let gone = uninstaller.orphans.first(where: { $0.bundleID == Self.goneID }) else {
            throw Failure("groups: \(uninstaller.orphans.map(\.bundleID))")
        }
        try expect(gone.appName == "Gone App", "the app is named \(gone.appName ?? "nil")")
        let levels = Dictionary(gone.items.map { ($0.path, $0.confidence) }, uniquingKeysWith: { a, _ in a })
        try expect(levels == [sure: .high, byName: .medium], "its items: \(levels)")
        let all = uninstaller.orphans.flatMap(\.items)
        try expect(all.first { $0.path == unknown }?.confidence == .low, "the unknown tool's item: \(all.map(\.path))")
        try expect(!all.contains { $0.path.contains("/com.apple.") }, "an item of macOS was offered")
        try expect(uninstaller.orphanTicked == [sure], "ticked: \(uninstaller.orphanTicked.sorted())")
        try expect(uninstaller.orphans.first?.confidence == .high, "the surest group is not first")

        uninstaller.removeOrphans()
        try await waitUntil("the removal", limit: 30) { uninstaller.phase == .done }
        guard let report = uninstaller.report else { throw Failure("no report") }
        try expect(report.results.map(\.path) == [sure], "moved: \(report.results.map(\.path))")
        try checkTrashed(report.results)
        try expect(exists(byName) && exists(unknown), "an unticked item was moved")
        uninstaller.showList()
        // The made-up Trash would show up in Smart Clean; it moves out of the home, still inside the sandbox.
        try FileManager.default.moveItem(atPath: try sandboxed(home + "/.Trash"), toPath: try sandboxed(state + "/old-trash"))
    }

    /// Login Items lists the sandbox's launch agents and daemon, refuses Apple's and the daemon, and turns off your
    /// own agent: launchd (a stand-in here) is asked to stop it and its plist goes to the Trash.
    private func loginItemsScenario() async throws {
        let login = model.loginItems
        guard let control = AppEnvironment.launchControl as? RecordingLaunchControl else { throw Failure("launchctl is not stood in for") }
        model.openUninstaller(section: .loginItems)
        defer { model.uninstaller.section = .apps }
        try await expectSheet("Uninstaller")
        try await waitUntil("the login items", limit: 60) { login.loaded && !login.isLoading }
        let byLabel = Dictionary(login.items.map { ($0.label, $0) }, uniquingKeysWith: { a, _ in a })
        guard let agent = byLabel[Self.agentLabel] else { throw Failure("items: \(login.items.map(\.label))") }
        try expect(agent.domain == .userAgent && agent.isLoaded == true && agent.program == "/usr/bin/true",
                   "the agent reads as \(agent)")
        guard let daemon = byLabel["io.github.roomy.flowdaemon"] else { throw Failure("no daemon in \(login.items.map(\.label))") }
        try expect(daemon.domain == .systemDaemon && login.refusal(for: daemon) != nil, "the daemon could be turned off")
        guard let apple = byLabel["com.apple.flowtest"] else { throw Failure("no Apple agent") }
        try expect(login.refusal(for: apple) != nil, "Apple's agent could be turned off")
        try expect(login.refusal(for: agent) == nil, "the agent is refused: \(login.refusal(for: agent) ?? "")")

        login.turnOff(agent)
        try await waitUntil("turning off", limit: 30) { login.turningOff == nil && login.lastResult != nil }
        guard let result = login.lastResult else { throw Failure("no result") }
        try checkTrashed([result])
        try expect(control.bootedOut == [Self.agentLabel], "launchd was asked to stop \(control.bootedOut)")
        try expect(!login.items.contains { $0.label == Self.agentLabel }, "the agent is still listed")
        try expect(exists(home + "/Library/LaunchAgents/com.apple.flowtest.plist"), "Apple's agent was moved")
    }

    /// Installers finds the made-up package whose app is gone, offers what it left unticked, and moves only what
    /// is ticked.
    private func installersScenario() async throws {
        let receipts = model.receipts
        let uninstaller = model.uninstaller
        model.openUninstaller(section: .installers)
        defer { uninstaller.section = .apps }
        try await expectSheet("Uninstaller")
        try await waitUntil("the receipts", limit: 60) { receipts.loaded && !receipts.isLoading }
        guard let finding = receipts.findings.first(where: { $0.package.id == "io.github.roomy.flowpkg" }) else {
            throw Failure("findings: \(receipts.findings.map(\.package.id))")
        }
        let system = sandbox + "/system"
        let engine = system + "/Library/Application Support/FlowTool"
        let tool = system + "/usr/local/bin/flowtool"
        try expect(finding.appName == "Flow Tool", "the app is named \(finding.appName)")
        try expect(Set(finding.leftovers.map(\.path)) == [engine, tool], "leftovers: \(finding.leftovers.map(\.path))")
        try expect(receipts.ticked.isEmpty, "something was ticked by itself: \(receipts.ticked.sorted())")
        try expect(uninstaller.removedByReceipts.contains { $0.name == "Flow Tool" }, "the removed app was not passed on")
        try await waitUntil("the app list", limit: 30) { uninstaller.phase == .ready }

        receipts.toggle(tool)
        let items = receipts.tickedItems
        uninstaller.removeFiles(items.map(\.path), sizes: Dictionary(items.map { ($0.path, $0.bytes) }, uniquingKeysWith: { a, _ in a }))
        try await waitUntil("the removal", limit: 30) { uninstaller.phase == .done }
        guard let report = uninstaller.report else { throw Failure("no report") }
        try expect(report.results.map(\.path) == [tool], "moved: \(report.results.map(\.path))")
        try checkTrashed(report.results)
        try expect(exists(engine), "an unticked leftover was moved")
        try expect(receipts.findings.first?.leftovers.map(\.path) == [engine], "the moved file is still listed")
        uninstaller.showList()
    }

    /// The unused languages of an unsigned app are offered unticked; a ticked one goes to the Trash and the app stays.
    private func languagesScenario() async throws {
        let uninstaller = model.uninstaller
        let appPath = home + "/Applications/Polyglot.app"
        model.openUninstaller(section: .apps)
        try await expectSheet("Uninstaller")
        try await waitUntil("the app list", limit: 60) { uninstaller.phase == .ready && uninstaller.measured.contains(appPath) }
        guard let app = uninstaller.apps.first(where: { $0.path == appPath }) else { throw Failure("Polyglot is not listed") }
        uninstaller.select(app)
        try await waitUntil("the languages", limit: 30) { !uninstaller.isFindingLeftovers && uninstaller.languages != nil }
        let resources = appPath + "/Contents/Resources/"
        let folders = Set(uninstaller.removableLanguages.map(\.path))
        try expect(folders.isSuperset(of: [resources + "de.lproj", resources + "ja.lproj"]) &&
                   !folders.contains(resources + "en.lproj") && !folders.contains(resources + "Base.lproj"),
                   "offered: \(folders.sorted())")
        try expect(uninstaller.ticked.isDisjoint(with: folders), "a language was ticked by itself")

        uninstaller.toggle(appPath)
        uninstaller.toggle(resources + "de.lproj")
        uninstaller.uninstall()
        try await waitUntil("the removal", limit: 30) { uninstaller.phase == .done }
        guard let report = uninstaller.report else { throw Failure("no report") }
        try expect(report.results.map(\.path) == [resources + "de.lproj"], "moved: \(report.results.map(\.path))")
        try checkTrashed(report.results)
        try expect(exists(appPath) && exists(resources + "ja.lproj"), "the app or another language was moved")
        uninstaller.showList()
    }

    /// "Uninstall with RoomyDisk" in Finder's Services menu: the Info.plist offers it for apps, and handing the service
    /// an app opens the Uninstaller with it chosen, also for an app outside the app folders. Nothing is removed.
    private func finderServiceScenario() async throws {
        let services = Bundle.main.object(forInfoDictionaryKey: "NSServices") as? [[String: Any]] ?? []
        guard let entry = services.first(where: { $0["NSMessage"] as? String == "uninstallApp" }) else {
            throw Failure("the Info.plist offers no uninstall service: \(services)")
        }
        try expect((entry["NSSendFileTypes"] as? [String])?.contains("com.apple.application-bundle") == true,
                   "the service is not offered for apps: \(entry)")
        try expect(UninstallService.shared.responds(to: Selector(("uninstallApp:userData:error:"))), "the service method is missing")

        func send(_ paths: [String]) -> String? {
            let board = NSPasteboard(name: NSPasteboard.Name("io.github.roomy.flow-service"))
            board.clearContents()
            board.writeObjects(paths.map { URL(fileURLWithPath: $0) as NSURL })
            var error: NSString?
            UninstallService.shared.uninstallApp(board, userData: nil, error: &error)
            board.releaseGlobally()
            return error as String?
        }
        let uninstaller = model.uninstaller
        try expect(send([home + "/Movies/holiday.mov"]) != nil, "a film was accepted as an app")
        try expect(!model.showUninstaller, "the Uninstaller opened for a film")

        let polyglot = home + "/Applications/Polyglot.app"
        try expect(send([home + "/Movies/holiday.mov", polyglot]) == nil, "the app was refused")
        try await expectSheet("Uninstaller")
        try await waitUntil("Polyglot to be chosen", limit: 30) { uninstaller.selectedApp?.path == polyglot }
        try expect(uninstaller.section == .apps, "the Uninstaller shows \(uninstaller.section)")
        try await waitUntil("its leftovers", limit: 30) { !uninstaller.isFindingLeftovers }
        await closeSheets()

        // An app somewhere else, as when it is run from Downloads.
        let elsewhere = "Downloads/Elsewhere.app/Contents"
        try writePlist(elsewhere + "/Info.plist", ["CFBundleIdentifier": "io.github.roomy.elsewhere", "CFBundleName": "Elsewhere",
                                                   "CFBundlePackageType": "APPL"])
        let path = home + "/Downloads/Elsewhere.app"
        try expect(send([path]) == nil, "the app outside Applications was refused")
        try await expectSheet("Uninstaller")
        try await waitUntil("Elsewhere to be chosen", limit: 30) { uninstaller.selectedApp?.path == path }
        try expect(uninstaller.ticked.contains(path), "the chosen app is not ticked for review")
        try expect(exists(path), "the app was moved")
    }

    /// Updates lists the apps with feeds and from the App Store, asks nothing until Check, then finds Feedy's newer
    /// version from the made-up feed. Nothing is opened or downloaded.
    private func appUpdatesScenario() async throws {
        let updates = model.appUpdates
        let uninstaller = model.uninstaller
        model.openUninstaller(section: .updates)
        defer { uninstaller.section = .apps }
        try await expectSheet("Uninstaller")
        try await waitUntil("the apps to check", limit: 60) { uninstaller.phase == .ready && !updates.apps.isEmpty }
        let names = Set(updates.apps.map(\.name))
        try expect(names == ["Feedy", "Fresh", "Lost", "Storey"], "apps to check: \(names.sorted())")
        try expect(updates.available.isEmpty && updates.checkedAt == nil && !updates.isChecking, "it checked before being asked")
        try expect(updates.appStoreApps.map(\.name) == ["Storey"], "App Store apps: \(updates.appStoreApps.map(\.name))")

        updates.check()
        try await waitUntil("the check", limit: 30) { !updates.isChecking }
        try expect(updates.available.map(\.app.name) == ["Feedy"], "updates: \(updates.available.map(\.app.name))")
        let item = updates.available[0].item
        try expect(item.displayVersion == "1.2" && item.downloadURL?.absoluteString == "https://updates.example.invalid/feedy/Feedy-1.2.zip",
                   "the update reads as \(item)")
        try expect(updates.upToDateCount == 1, "\(updates.upToDateCount) up to date")
        try expect(updates.failed.map(\.app.name) == ["Lost"], "failed: \(updates.failed.map(\.app.name))")
    }

    /// Smart Clean finds the caches, logs and an Xcode archive, and moves only what it ticks by itself.
    private func smartCleanScenario() async throws {
        try makeJunk()
        let smart = model.smartClean
        model.openSmartClean()
        try expect(model.showSmartClean, "the Smart Clean sheet was not asked for")
        try await expectSheet("Smart Clean")
        try await waitUntil("the junk search", limit: 60) { smart.phase == .ready }
        let byID = Dictionary(smart.findings.map { ($0.id, Set($0.paths)) }, uniquingKeysWith: { a, _ in a })
        try expect(byID["caches"] == [cachePath] && byID["logs"] == [logPath] && byID["archives"] == [archivePath],
                   "findings: \(byID)")
        try expect(Set(smart.selectedItems.map(\.path)) == [cachePath, logPath],
                   "ticked: \(smart.selectedItems.map(\.path))")
        smart.clean()
        try await waitUntil("the clean", limit: 30) { smart.phase == .done }
        guard let report = smart.report else { throw Failure("no report") }
        try expect(Set(report.results.map(\.path)) == [cachePath, logPath], "moved: \(report.results.map(\.path))")
        try checkTrashed(report.results)
        try expect(exists(archivePath), "the Xcode archive, which needs a review first, was moved")
        try expect(smart.findings.map(\.id) == ["archives"], "left in Smart Clean: \(smart.findings.map(\.id))")
        let cacheGone = try isRemoved(cachePath), logGone = try isRemoved(logPath)
        try expect(cacheGone && logGone, "the main scan still has the cleaned junk")
    }

    /// Cloud Space finds the fake iCloud Drive and Dropbox folders and offers nothing that is not safely in the cloud.
    private func cloudSpaceScenario() async throws {
        let cloud = model.cloudSpace
        model.openCloudSpace()
        try await expectSheet("Cloud Space")
        try await waitUntil("the cloud search", limit: 60) { cloud.phase == .ready }
        let names = Set(cloud.providers.map(\.name))
        try expect(names == ["iCloud Drive", "Dropbox", "Google Drive"], "providers: \(names.sorted())")
        try expect(cloud.findings.unavailable.map(\.rootPath) == [stuckDrivePath],
                   "not available: \(cloud.findings.unavailable.map(\.rootPath))")
        try expect(cloud.findings.evictableBytes == 0 && cloud.selectedItems.isEmpty,
                   "files that are not in the cloud were offered: \(cloud.selectedItems.map(\.path))")
        cloud.removeDownloads()
        try expect(cloud.phase == .ready, "removing with nothing ticked started")
        try expect(exists(home + "/Library/CloudStorage/Dropbox/Documents/report.pdf"), "a Dropbox file is gone")
    }

    /// What Is This? explains known folders from the list, keeps what the safety rules block, and labels a guess
    /// (from a stand-in that calls everything safe) as a guess that still can't make a blocked item removable.
    private func explainScenario() async throws {
        let explain = model.explain
        model.explainItem(try node(home + "/Library/Caches"))
        try await expectSheet("What Is This?")
        try expect(explain.explanation?.title == "App caches" && explain.explanation?.safety == .rebuilds
                   && explain.explanation?.source == .builtIn, "caches: \(String(describing: explain.explanation))")

        model.explainItem(try node(keychainPath))
        try expect(explain.explanation?.safety == .keep && explain.explanation?.blockedReason != nil,
                   "keychains: \(String(describing: explain.explanation))")

        let notes = home + "/Projects/app/notes.txt"
        model.explainItem(try node(notes))
        try expect(explain.explanation == nil && explain.canGuess, "notes.txt should be unknown and offer a guess")
        explain.guess()
        try await waitUntil("the guess", limit: 10) { explain.explanation != nil }
        try expect(explain.explanation?.source == .guess && explain.explanation?.safety == .safe,
                   "notes guess: \(String(describing: explain.explanation))")

        // Outside the sandbox everything is blocked: the careless guess must come back as Keep.
        let outside = "/private/var/roomy-unknown-item"
        explain.show(ExplainModel.Item(path: outside, name: "roomy-unknown-item", bytes: 1, isFolder: false, childNames: []))
        explain.guess()
        try await waitUntil("the guess", limit: 10) { explain.explanation != nil }
        try expect(explain.explanation?.source == .guess && explain.explanation?.safety == .keep
                   && explain.explanation?.blockedReason != nil, "blocked guess: \(String(describing: explain.explanation))")
        try expect(exists(notes), "explaining changed a file")
    }

    /// The Shortcuts actions: Find Junk and Get Free Space only look; Clean Junk's work (after its confirmation,
    /// which only Shortcuts can show) moves exactly Smart Clean's default-ticked items through the safety rules.
    private func shortcutsScenario() async throws {
        try makeJunk()
        _ = try await FindJunkIntent().perform()
        _ = try await GetFreeSpaceIntent().perform()
        try expect(exists(cachePath) && exists(logPath), "Find Junk moved something")
        let clean = ShortcutsJunk.clean(for: .shortcuts)
        let items = await clean.items()
        try expect(Set(items.map(\.path)) == [cachePath, logPath], "Clean Junk would move \(items.map(\.path))")
        let report = clean.clean(items)
        try checkTrashed(report.results)
        try expect(exists(archivePath), "the Xcode archive, which needs a review first, was moved")
        try expect(AppEnvironment.history?.load().last?.tool == .shortcuts, "the clean is not in the history as Shortcuts")
        try expect(ShortcutText.cleaned(report).contains("\(report.succeeded.count)"), ShortcutText.cleaned(report))
    }

    /// The Space Freed history lists the cleans of the scenarios before it, by tool, with their items still in the
    /// Trash; it only reads.
    private func historyScenario() async throws {
        let written = AppEnvironment.history?.load() ?? []
        try expect(!written.isEmpty, "the cleanup history in the sandbox is empty")
        let history = model.history
        model.openHistory()
        try await expectSheet("Space Freed")
        try await waitUntil("the history to load", limit: 20) { history.loaded && !history.isLoading }
        let summary = history.history
        let tools = Set(summary.tools.map(\.tool))
        try expect(summary.freedBytes == SpaceFreedHistory(reports: written).freedBytes && summary.freedBytes > 0,
                   "freed \(summary.freedBytes)")
        for tool in [CleanupTool.review, .smartClean, .duplicates] {
            try expect(tools.contains(tool), "no \(tool.rawValue) cleans in the history: \(tools.map { $0?.rawValue ?? "none" })")
        }
        try expect(summary.months.count == 12 && summary.months.last?.freedBytes == summary.entries
            .filter { Calendar.current.isDate($0.date, equalTo: Date(), toGranularity: .month) }.reduce(0) { $0 + $1.freedBytes },
                   "this month's bar is \(summary.months.last?.freedBytes ?? -1)")
        let smart = summary.entries(of: .smartClean).first
        try expect(smart?.items.contains { $0.path == cachePath } == true, "the Smart Clean entry has \(smart?.items.map(\.path) ?? [])")
        guard let item = smart?.items.first(where: { $0.path == cachePath }) else { throw Failure("no cache item") }
        try expect(history.isInTrash(item), "the cleaned cache is not shown as still in the Trash")
        history.grouping = .tool
        try? await Task.sleep(for: .milliseconds(300))
        history.grouping = .date
        try expect(exists(item.trashedTo ?? ""), "opening the history changed the Trash")
    }

    /// Usage History: one sample a day however often it is recorded, one alert a day for a fast rise, the screen opens on
    /// that disk with the rise as its biggest jump, the alert's notice leads back to it, and clearing removes the file.
    private func usageHistoryScenario() async throws {
        let recordPath = state + "/usage-history-flow.json"
        try? FileManager.default.removeItem(atPath: recordPath)
        let store = UsageHistoryStore(fileURL: URL(fileURLWithPath: recordPath))
        let reading = VolumeUsageReading(id: "FLOW-/", name: "Macintosh HD", path: "/", isStartup: true,
                                         total: 500_000_000_000, free: 300_000_000_000)
        let source = FixedVolumeUsageSource([reading])
        let now = Date()
        _ = await UsageMonitor.record(source: source, store: store, now: now)
        _ = await UsageMonitor.record(source: source, store: store, now: now)
        let recorded = store.load().volumes.first { $0.id == "FLOW-/" }?.samples.count ?? 0
        try expect(recorded == 1, "recording twice on one day saved \(recorded) samples, not 1")

        // Yesterday the disk held 200 GB in use; today it holds 30 GB more, on a 500 GB disk.
        let base: Int64 = 200_000_000_000
        let total: Int64 = 500_000_000_000
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now) ?? now.addingTimeInterval(-86_400)
        let history = UsageHistory(volumes: [
            VolumeUsageHistory(id: "FLOW-/", name: "Macintosh HD", path: "/", isStartup: true, lastSeen: now, samples: [
                UsageSample(day: UsageTrend.dayKey(yesterday), date: yesterday, total: total, free: total - base),
                UsageSample(day: UsageTrend.dayKey(now), date: now, total: total, free: total - base - 30_000_000_000),
            ]),
        ])
        try AppEnvironment.usageHistoryStore.save(history)
        UsageMonitor.clearAlertRecord()
        let posted = await UsageMonitor.postAlerts(history: history, volumes: ["FLOW-/"], now: now)
        try expect(posted == 1, "\(posted) usage alerts were posted, expected 1")
        try expect(Notices.recorded.last == "usage.FLOW-/", "the last notice is \(Notices.recorded.last ?? "none")")
        let again = await UsageMonitor.postAlerts(history: history, volumes: ["FLOW-/"], now: now)
        try expect(again == 0, "\(again) more usage alerts were posted the same day, expected 0")

        let usage = model.usageHistory
        model.openUsageHistory()
        try await waitUntil("the usage history to load", limit: 10) { usage.loaded && !usage.isLoading }
        try expect(model.showUsageHistory, "Usage History did not open")
        try expect(usage.volume?.id == "FLOW-/", "Usage History shows \(usage.volume?.id ?? "nothing")")
        let jump = usage.jumps.first?.delta ?? 0
        try expect(jump == 30_000_000_000, "the biggest jump is \(jump) bytes, expected 30 GB")

        // Hourly readings are Premium only: a free copy saves none and reads none, and the hourly ranges are locked.
        try? FileManager.default.removeItem(atPath: store.hourly.fileURL.path)
        let freeAdded = try store.recordHourly([reading], now: now, entitlements: .free)
        try expect(freeAdded.isEmpty, "a free copy recorded \(freeAdded) hourly")
        try expect(!exists(store.hourly.fileURL.path), "the hourly file was written for a free copy")

        // Premium: one reading an hour, so two readings in the same hour are one sample, and an hour later is another.
        _ = try store.recordHourly([reading], now: now, entitlements: .premium)
        _ = try store.recordHourly([reading], now: now, entitlements: .premium)
        let sameHour = store.hourly.load().volume("FLOW-/")?.samples.count ?? 0
        try expect(sameHour == 1, "two readings in one hour saved \(sameHour) hourly samples, not 1")
        _ = try store.recordHourly([reading], now: now.addingTimeInterval(3_600), entitlements: .premium)
        let nextHour = store.hourly.load().volume("FLOW-/")?.samples.count ?? 0
        try expect(nextHour == 2, "readings in two hours saved \(nextHour) hourly samples, not 2")

        usage.range = .weekHourly
        usage.isPremium = false
        try expect(usage.isLocked, "the hourly week is not locked for a free copy")
        try expect(usage.samples.isEmpty, "a free copy has \(usage.samples.count) hourly samples on show")
        usage.isPremium = true
        try expect(!usage.isLocked, "the hourly week is still locked with Premium")
        usage.range = .month
        usage.isPremium = UsageMonitor.entitlements.isPremium

        try expect(AppDelegate.route(forNotification: "usage.FLOW-/") == .usageHistory("FLOW-/"),
                   "the usage notice leads to \(AppDelegate.route(forNotification: "usage.FLOW-/"))")

        usage.clear()
        try expect(!exists(AppEnvironment.usageHistoryStore.fileURL.path), "the usage history file is still there after Clear")
        try expect(usage.history.isEmpty, "the usage history is not empty after Clear")
        model.showUsageHistory = false
    }

    /// A Google Drive whose app is running sits next to the one that isn't: its downloaded files are grouped inside
    /// My Drive and "Remove Downloads" evicts them through the File Provider path (a stand-in here, so nothing is
    /// changed), while the stuck one is skipped as "isn't running".
    private func googleDriveScenario() async throws {
        let root = home + "/Library/CloudStorage/GoogleDrive-work@example.com"
        try write("Library/CloudStorage/GoogleDrive-work@example.com/My Drive/Reports/q3.pdf", bytes: 60_000, fill: 17)
        let report = root + "/My Drive/Reports/q3.pdf"
        let cloud = model.cloudSpace
        let evictor = FlowEvictor()
        cloud.status = FlowCloudStatus(uploadedUnder: root)
        cloud.evictor = evictor
        defer {
            cloud.status = SystemCloudStatus()
            cloud.evictor = SystemCloudEvictor()
        }
        model.openCloudSpace()
        try await expectSheet("Cloud Space")
        try await waitUntil("the cloud search", limit: 60) { cloud.phase == .ready }
        try expect(cloud.findings.unavailable.map(\.rootPath) == [stuckDrivePath],
                   "not available: \(cloud.findings.unavailable.map(\.rootPath))")
        try expect(CloudGuard.unavailableNote(for: stuckDrivePath).contains("Google Drive isn't running"),
                   CloudGuard.unavailableNote(for: stuckDrivePath))
        guard let drive = cloud.findings.providers.first(where: { $0.provider.rootPath == root }) else {
            throw Failure("the running Google Drive is not listed: \(cloud.findings.providers.map(\.provider.title))")
        }
        try expect(drive.provider.title == "Google Drive (work@example.com)", drive.provider.title)
        try expect(drive.groups.map(\.name) == ["My Drive › Reports"], "groups: \(drive.groups.map(\.name))")
        cloud.setAll(drive, selected: true)
        try expect(cloud.selectedItems.map(\.path) == [report], "ticked: \(cloud.selectedItems.map(\.path))")
        cloud.removeDownloads()
        try await waitUntil("the downloads to be removed", limit: 20) { cloud.phase == .done }
        try expect(evictor.evicted == [report], "evicted: \(evictor.evicted)")
        try expect(cloud.report?.freedBytes ?? 0 > 0, "nothing freed")
        try expect(exists(report), "the Google Drive file was moved or deleted")
    }

    /// Cloud Backup finds two big files nobody used for a year, moves the one left ticked into the fake iCloud Drive
    /// (next to a file with its name, with an alias in its old place and a record in the sandbox), then restores it.
    /// Space Changes compares the newest saved sizes with the ones from about a week ago. A 30 MB file is added to
    /// Movies after the first record was saved, so Movies grew by it and so did the whole folder. Showing a change on
    /// the map selects its folder, and one saved record is not enough to compare.
    private func spaceChangesScenario() async throws {
        let store = AppEnvironment.scanHistory
        try expect(isInSandbox(store.directory), "the history is at \(store.directory)")
        let movies = home + "/Movies"
        let file = try sandboxed(movies + "/space change.bin")
        let pictures = home + "/Pictures"
        defer {
            try? FileManager.default.removeItem(atPath: file)
            store.remove(root: pictures)
        }
        store.remove(root: home)

        model.scan(path: home, useCache: false)
        try await waitUntil("the first scan", limit: 60) { if case .ready = model.state { return !model.isRefreshing }; return false }
        // The record is written off the main thread, so wait for it.
        try await waitUntil("the saved size record", limit: 20) { !store.records(for: home).isEmpty }
        guard let first = store.records(for: home).first else { throw Failure("the scan saved no size record") }
        try expect(first.bytes(at: movies) != nil, "the saved record has no size for Movies")

        // A record from eight days ago, as the folder was before the file was added.
        try store.append(FolderSizes(rootPath: home, date: Date().addingTimeInterval(-8 * 86_400),
                                     volumeID: first.volumeID, sizes: first.sizes))
        try write("Movies/space change.bin", bytes: 30_000_000, fill: 31)
        model.scan(path: home, useCache: false)
        try await waitUntil("the second scan", limit: 60) { if case .ready = model.state { return !model.isRefreshing }; return false }
        let movedOnDisk = first.bytes(at: movies).map { $0 + 30_000_000 } ?? .max
        try await waitUntil("the second size record", limit: 20) {
            (store.records(for: home).first?.bytes(at: movies) ?? 0) >= movedOnDisk
        }
        let records = store.records(for: home)
        try expect(records.count == 2, "\(records.count) records were saved, expected 2 (today's and the one from eight days ago)")

        model.openSpaceChanges()
        try await expectSheet("Space Changes")
        let changes = model.spaceChanges
        try await waitUntil("the comparison", limit: 10) { changes.loaded }
        guard let comparison = changes.comparison else { throw Failure("no comparison was made") }
        try expect(!comparison.baseline.isFallback, "the eight-day-old record was not used as the week-ago record")
        let old = comparison.baseline.record, new = comparison.newest
        let moved = (new.bytes(at: movies) ?? 0) - (old.bytes(at: movies) ?? 0)
        try expect(moved >= 30_000_000, "Movies grew by \(moved) bytes, expected at least 30 MB")
        guard let entry = changes.grew.first(where: { $0.path == movies }) else {
            throw Failure("Movies is not in Grew: \(changes.grew.map(\.path))")
        }
        try expect(entry.delta == moved, "Movies changed by \(entry.delta), the records say \(moved)")
        let total = (new.rootBytes ?? 0) - (old.rootBytes ?? 0)
        try expect(changes.totalDelta == total && total >= 30_000_000, "the total change is \(changes.totalDelta ?? 0), expected \(total)")

        // Drilling in lists the changes inside the folder; going back shows the whole folder again.
        changes.drill(into: movies)
        try expect(changes.isDrilled && changes.focus == movies, "drilling into Movies did not work")
        changes.showAll()
        try expect(!changes.isDrilled, "going back did not show the whole folder")

        // Show in Map selects the folder on the map and closes the sheet.
        let tree = try self.tree
        try expect(model.canShowInMap(movies), "Movies is not in the scan")
        model.showInMap(movies)
        try expect(!model.showSpaceChanges, "the sheet stayed open after Show in Map")
        try expect(model.selection.map { tree.path(of: $0) } == movies, "the selection is \(model.selection.map { tree.path(of: $0) } ?? "none")")
        try expect(tree.path(of: model.currentFolder) == home, "the map is in \(tree.path(of: model.currentFolder)), not the folder above Movies")

        // One saved record is not enough to compare: there is nothing to show beyond the empty state.
        store.remove(root: pictures)
        try store.append(FolderSizes(rootPath: pictures, date: Date(), sizes: [pictures: 1_000_000]))
        changes.open(root: pictures)
        try await waitUntil("the single record", limit: 10) { changes.loaded }
        try expect(changes.comparison == nil && changes.recordCount == 1,
                   "one record gave comparison \(changes.comparison != nil), \(changes.recordCount) records")
    }

    /// The sidebar's Drives section lists the external drive and the network share, not the startup disk. The share
    /// did not answer, so it is marked Not answering and cannot be opened. Names come from the drive that holds a path.
    private func drivesScenario() async throws {
        let drives = model.drives
        try await waitUntil("the drive list", limit: 20) { drives.startup != nil && drives.others.count == 2 }
        try expect(drives.startup?.path == "/", "the startup disk is \(drives.startup?.path ?? "missing")")
        guard let backup = drives.others.first(where: { $0.path == "/Volumes/Flow Backup" }),
              let nas = drives.others.first(where: { $0.path == "/Volumes/Flow NAS" }) else {
            throw Failure("the drives are \(drives.others.map(\.path))")
        }
        try expect(backup.kind == .external && backup.isResponding, "Flow Backup is \(backup.kind), responding \(backup.isResponding)")
        try expect(nas.kind == .network && !nas.isResponding, "Flow NAS is \(nas.kind), responding \(nas.isResponding)")
        try expect(!Location(drive: nas).isAnswering && Location(drive: backup).isAnswering,
                   "the sidebar rows do not show which drive is not answering")
        try expect(drives.driveName(for: "/Volumes/Flow NAS/Projects") == "Flow NAS", "the name for a folder on the share is \(drives.driveName(for: "/Volumes/Flow NAS/Projects"))")
        try expect(drives.driveName(for: home) == "Macintosh HD", "the name for the home folder is \(drives.driveName(for: home))")
    }

    /// A watched folder over its limit gets one notice when a rescan finds it, which the flow test records instead of
    /// posting. A second rescan the same day posts none, and a click on the notice leads to Space Changes.
    private func growthAlertsScenario() async throws {
        let movies = home + "/Movies"
        let defaults = AppEnvironment.defaults
        let savedRules = defaults.data(forKey: GrowthAlertSettings.rulesKey)
        let savedAlerts = defaults.object(forKey: GrowthAlertSettings.lastAlertsKey)
        defer {
            defaults.set(savedRules, forKey: GrowthAlertSettings.rulesKey)
            defaults.set(savedAlerts, forKey: GrowthAlertSettings.lastAlertsKey)
        }
        GrowthAlertSettings.rules = GrowthAlertRules(folders: [WatchedFolder(path: movies, thresholdBytes: 1_000_000)])
        GrowthAlertSettings.lastAlerts = [:]
        func growthNotices() -> [String] {
            Notices.recorded.filter { $0.hasPrefix(GrowthAlertNotifier.identifierPrefix) }
        }
        let before = growthNotices().count

        let first = Date()
        model.rescan()
        try await waitUntil("the rescan", limit: 60) {
            if case .ready = model.state { return !model.isRefreshing }
            return false
        }
        try await waitUntil("the size record of the rescan", limit: 30) {
            (AppEnvironment.scanHistory.records(for: home).first?.date ?? .distantPast) >= first
        }
        try await waitUntil("the growth notice", limit: 30) { growthNotices().count > before }
        // The notice goes out before the alert time is saved, so wait for the save too.
        try await waitUntil("the alert time for Movies", limit: 30) { GrowthAlertSettings.lastAlerts[movies] != nil }
        let fresh = growthNotices()
        try expect(fresh.count == before + 1, "the rescan posted \(fresh.count - before) growth notices, expected 1")
        try expect(fresh.last == GrowthAlertNotifier.identifierPrefix + movies, "the notice is for \(fresh.last ?? "nothing")")
        try expect(GrowthAlertSettings.lastAlerts[movies] != nil, "the alert time for Movies was not kept")
        try expect(AppDelegate.route(forNotification: fresh.last ?? "") == .watchedFolder(movies), "the notice leads to the wrong place")

        let second = Date()
        model.rescan()
        try await waitUntil("the second rescan", limit: 60) {
            if case .ready = model.state { return !model.isRefreshing }
            return false
        }
        try await waitUntil("the second size record", limit: 30) {
            (AppEnvironment.scanHistory.records(for: home).first?.date ?? .distantPast) >= second
        }
        try? await Task.sleep(for: .seconds(1))
        try expect(growthNotices().count == before + 1, "a second scan the same day posted another growth notice")

        // The click opens Space Changes with Movies selected on the map.
        MainWindow.show(.watchedFolder(movies))
        try await expectSheet("Space Changes")
        try expect(model.spaceChanges.focus == movies, "Space Changes shows \(model.spaceChanges.focus ?? "nothing") instead of Movies")
        await closeSheets()
    }

    /// The background check, run in this process the way the launch agent would run it: it quick-rescans the last
    /// scanned folder, records the sizes and the time, and never registers the launch agent (the flow test only logs).
    private func backgroundCheckScenario() async throws {
        let defaults = AppEnvironment.defaults
        let store = AppEnvironment.scanHistory
        let projects = home + "/Projects"
        let before = store.records(for: home).first?.bytes(at: projects) ?? 0
        defaults.removeObject(forKey: BackgroundCheckSettings.lastCheckKey)
        // The event id of the saved scan: the change is the first thing after it.
        let since = AppEnvironment.scanCache.load(root: home)?.journalID ?? 0
        try expect(since > 0, "the saved scan has no FSEvents id to check from")
        // A file added since the last scan, so the check has something to find.
        try write("Projects/background.bin", bytes: 1_500_000, fill: 26)
        defer { try? FileManager.default.removeItem(atPath: projects + "/background.bin") }
        // Wait until FSEvents reports the new file, rather than sleeping and hoping it was written.
        var reported = false
        let deadline = Date().addingTimeInterval(60)
        while !reported && Date() < deadline {
            let history = await ChangeJournal.changes(under: home, since: since)
            reported = history?.changes.contains { $0.path.hasPrefix(projects) } ?? false
            if !reported { try? await Task.sleep(for: .milliseconds(200)) }
        }
        try expect(reported, "FSEvents did not report the new file in Projects")

        let start = Date()
        let result = await BackgroundChecker.run(root: home, now: start, timeLimit: 120)
        guard case .checked(let quick, _) = result else { throw Failure("the background check gave \(result)") }
        try expect(quick, "the background check scanned everything again although the saved scan was there")

        let newest = store.records(for: home).first
        try expect((newest?.date ?? .distantPast) >= start.addingTimeInterval(-1), "no size record from the check was saved")
        let grown = (newest?.bytes(at: projects) ?? 0) - before
        try expect(grown > 1_000_000, "the record shows Projects grew by \(grown) bytes, expected about 1.5 MB")
        let stamp = defaults.double(forKey: BackgroundCheckSettings.lastCheckKey)
        try expect(abs(stamp - start.timeIntervalSince1970) < 60, "the time of the check was not recorded")
        try expect(BackgroundCheckSettings.lastCheck != nil, "the last check is not read back")

        // A weekly check that ran a moment ago is not due again; turning the launch agent on only logs in the flow test.
        try expect(!BackgroundCheckPolicy.isDue(.weekly, lastCheck: BackgroundCheckSettings.lastCheck, now: Date()),
                   "a weekly check is due again the same day")
        try BackgroundCheckAgent.setEnabled(true)
        try expect(BackgroundCheckAgent.status == .notRegistered, "the flow test registered the launch agent")
        say("flow: note background-check: quick \(quick), Projects grew by \(grown) bytes")
    }

    private func cloudBackupScenario() async throws {
        let backup = model.cloudBackup
        let render = home + "/Documents/Renders/final render.mov"
        let trip = home + "/Movies/Archive/trip 2019.mp4"
        let drive = home + "/Library/Mobile Documents/com~apple~CloudDocs"
        let clash = drive + "/RoomyDisk Backup/Documents/Renders/final render.mov"
        let manifest = state + "/cloud-backup.json"
        try write("Documents/Renders/final render.mov", bytes: 110_000_000, fill: 11)
        try write("Movies/Archive/trip 2019.mp4", bytes: 104_000_000, fill: 12)
        try write("Documents/Renders/preview.mov", bytes: 2_000_000, fill: 13)
        try write("Library/Mobile Documents/com~apple~CloudDocs/RoomyDisk Backup/Documents/Renders/final render.mov", bytes: 1_000, fill: 14)
        defer {
            // The big files are the test's own; they are removed so the sandbox stays small.
            for path in [render, trip, clash, drive + "/RoomyDisk Backup/Documents/Renders/final render 2.mov"] where isInSandbox(path) {
                try? FileManager.default.removeItem(atPath: path)
            }
            backup.now = { Date() }
        }
        try expect(AppEnvironment.cloudBackupManifest.fileURL.path == manifest, "the manifest is at \(AppEnvironment.cloudBackupManifest.fileURL.path)")

        backup.now = { Date().addingTimeInterval(400 * 86_400) }
        backup.minimumSize = .mb100
        backup.unusedFor = .months6
        backup.leavesAlias = true
        model.openCloudBackup()
        try await expectSheet("Cloud Backup")
        try await waitUntil("the search for old files", limit: 60) { backup.phase == .ready }
        try expect(AppEnvironment.defaults.integer(forKey: CloudBackupModel.Keys.minimumBytes) == 100_000_000, "the size was not kept")
        try expect(Set(backup.items.map(\.path)) == [render, trip], "found: \(backup.items.map(\.path))")
        try expect(backup.destination?.folderPath == drive, "the destination is \(backup.destination?.folderPath ?? "none")")
        // The sandbox has iCloud Drive, Dropbox and two Google Drive accounts (the stuck one and the work one).
        try expect(backup.destinations.map(\.provider.name).sorted() == ["Dropbox", "Google Drive", "Google Drive", "iCloud Drive"],
                   "destinations: \(backup.destinations.map(\.provider.name))")
        try expect(backup.destinations.first?.provider.name == "iCloud Drive", "iCloud Drive is not listed first")

        // A folder outside the cloud folders is refused with a warning.
        backup.use(folder: home + "/Documents")
        try expect(backup.destinationWarning != nil && backup.destination?.folderPath == drive, "a folder outside the cloud was accepted")

        // A longer threshold looks again and finds nothing; going back finds both.
        backup.unusedFor = .months24
        try await waitUntil("the search with two years", limit: 60) { backup.phase == .ready }
        try expect(backup.items.isEmpty, "two years found \(backup.items.map(\.path))")
        backup.unusedFor = .months6
        try await waitUntil("the search with six months", limit: 60) { backup.phase == .ready && !backup.items.isEmpty }

        guard let tripItem = backup.items.first(where: { $0.path == trip }) else { throw Failure("the trip is not listed") }
        backup.toggle(tripItem)
        try expect(backup.selectedItems.map(\.path) == [render], "ticked: \(backup.selectedItems.map(\.path))")
        backup.askToBackUp()
        try expect(backup.isConfirming && exists(render) && !FinderAliases().isAlias(render), "asking moved something")
        backup.backUp()
        try await waitUntil("the move", limit: 60) { backup.phase == .done }
        guard let report = backup.report, let record = report.succeeded.first?.record, report.results.count == 1 else {
            throw Failure("the move reported \(backup.report?.results ?? [])")
        }
        let moved = drive + "/RoomyDisk Backup/Documents/Renders/final render 2.mov"
        try expect(record.destinationPath == moved, "it went to \(record.destinationPath)")
        try expect(Self.fileSize(moved) >= 110_000_000, "the moved file is not whole")
        try expect(FinderAliases().isAlias(render), "no alias was left in its old place")
        try expect(exists(clash) && Self.fileSize(clash) < 100_000, "the file already in the cloud folder was changed")
        try expect(exists(trip) && !FinderAliases().isAlias(trip), "the unticked file was moved")
        try expect(AppEnvironment.cloudBackupManifest.load().map(\.originalPath) == [render], "the manifest is not right")
        try expect(!backup.items.contains { $0.path == render }, "the moved file is still listed")

        backup.showBackedUp()
        try expect(backup.tab == .backedUp && backup.records.map(\.id) == [record.id], "Backed Up lists \(backup.records.map(\.name))")
        try expect(backup.states[record.id] == .notSyncing, "the sandbox file reads as \(String(describing: backup.states[record.id]))")
        try expect(backup.freeable.isEmpty, "a file that is not uploaded can be freed")
        try? await Task.sleep(for: .milliseconds(600))

        backup.restore(record)
        try await waitUntil("the restore", limit: 30) { backup.restoring.isEmpty && backup.records.isEmpty }
        try expect(backup.notice == nil, "the restore said \(backup.notice ?? "")")
        try expect(exists(render) && !FinderAliases().isAlias(render) && Self.fileSize(render) >= 110_000_000,
                   "the file is not back in its old place")
        try expect(!exists(moved), "the file is still in the cloud folder")
        try expect(AppEnvironment.cloudBackupManifest.load().isEmpty, "the manifest still has the file")
        backup.tab = .review
        backup.minimumSize = .standard
        backup.cancel()
    }

    /// Folder Limits, in a folder under Downloads with a 4 MB limit: an old installer, an old archive folder (its files
    /// all 390 days old), a recent photo folder and a new note. Oldest top-level items first picks the installer and
    /// then the archive; oldest files first picks the installer and one archive file. The first plan is cleaned, the
    /// picks go to the test Trash and the folder ends under its limit. Then a new 3 MB file, 60 days old, goes over: the
    /// background check tells once and not again; with clean automatically on, the next check moves it.
    /// Auto Clean: a build artifacts rule over a projects folder previews only the old project's node_modules (not
    /// one without package.json, nor a recent project's). Turning it on waits for the preview's confirmation, and a
    /// check before that moves nothing. A rule whose folder is being scanned waits. Once on, the launch check moves
    /// node_modules to the Trash, says so, logs the run, and is not due again an hour later.
    private func autoCleanScenario() async throws {
        let auto = model.autoClean
        for rule in auto.rules { auto.remove(rule.id) }
        let busyBefore = AutoCleanWatch.busyFolders
        defer {
            for rule in auto.rules { auto.remove(rule.id) }
            AutoCleanWatch.busyFolders = busyBefore
            model.showAutoClean = false
        }
        let projects = DiskScanner.standardize(home + "/AutoCleanProjects")
        try write("AutoCleanProjects/oldweb/package.json", bytes: 2_000, fill: 51)
        try write("AutoCleanProjects/oldweb/src/index.js", bytes: 4_000, fill: 52)
        try write("AutoCleanProjects/oldweb/node_modules/left-pad/index.js", bytes: 2_000_000, fill: 53)
        try write("AutoCleanProjects/notes/node_modules/x.js", bytes: 500_000, fill: 54)
        try write("AutoCleanProjects/newweb/package.json", bytes: 2_000, fill: 55)
        try write("AutoCleanProjects/newweb/node_modules/x.js", bytes: 1_000_000, fill: 56)
        try age(projects + "/oldweb", days: 60)
        try age(projects + "/notes", days: 60)
        let oldModules = projects + "/oldweb/node_modules"

        // Library is refused with a reason.
        try expect(auto.add(.oldFiles, folders: [home + "/Library"]) == nil && auto.refusal != nil, "Library was accepted")
        auto.refusal = nil

        guard let rule = auto.add(.buildArtifacts, folders: [projects]) else {
            throw Failure("the projects folder was refused: \(auto.refusal ?? "")")
        }
        try expect(!rule.enabled && rule.confirmedAt == nil, "a new rule is on")
        model.openAutoClean()
        try await expectSheet("Auto Clean")
        try await waitUntil("the preview", limit: 60) { auto.previews[rule.id] != nil && !auto.busy.contains(rule.id) }
        let previewed = (auto.previews[rule.id]?.candidates ?? []).map { Self.resolved($0.path) }
        try expect(previewed == [Self.resolved(oldModules)], "the preview lists \(previewed)")

        // Turning on shows the preview first; until it is confirmed the rule is off and a check moves nothing.
        auto.setEnabled(rule.id, true)
        try expect(auto.confirmingEnable == rule.id && auto.rule(rule.id)?.isActive == false, "the rule turned on without a preview")
        let early = await AutoCleanWatch.check(atLaunch: true)
        try expect(early.isEmpty && exists(oldModules), "a rule that was not confirmed ran")
        try await waitUntil("the preview to turn on", limit: 60) { auto.previews[rule.id]?.rule == auto.rule(rule.id) }
        auto.confirmEnable()
        try expect(auto.rule(rule.id)?.isActive == true, "the rule is not on after the confirmation")

        // A scan of the folder holds the rule back.
        AutoCleanWatch.busyFolders = { [projects] }
        let held = await AutoCleanWatch.check(atLaunch: true)
        try expect(held.isEmpty && exists(oldModules), "the rule ran while its folder was being scanned")
        AutoCleanWatch.busyFolders = { [] }

        let noticesBefore = Notices.recorded.filter { $0.hasPrefix(AutoCleanWatch.identifierPrefix) }.count
        let runs = await AutoCleanWatch.check(atLaunch: true)
        try expect(runs.count == 1, "the launch check made \(runs.count) runs")
        guard let run = runs.first else { return }
        try expect(run.trashed.map { Self.resolved($0.path) } == [Self.resolved(oldModules)], "auto clean moved \(run.trashed.map(\.path))")
        for item in run.trashed { try checkTrashed(item.path, trash: item.trashedTo) }
        try expect(exists(projects + "/oldweb/src/index.js") && exists(projects + "/oldweb/package.json"), "the project's sources moved")
        try expect(exists(projects + "/newweb/node_modules") && exists(projects + "/notes/node_modules"), "a recent or unmarked folder moved")
        try expect(Notices.recorded.filter { $0.hasPrefix(AutoCleanWatch.identifierPrefix) }.count == noticesBefore + 1,
                   "the run said nothing")

        // Logged, and not due again until tomorrow.
        auto.reloadLog()
        try expect(auto.shownEntries.first?.trashed.count == 1, "the run is not in the history")
        let again = await AutoCleanWatch.check(atLaunch: false, now: Date().addingTimeInterval(3_600))
        try expect(again.isEmpty, "the rule ran again an hour later")
        auto.section = .history
        try? await Task.sleep(for: .milliseconds(400))
        auto.section = .rules

        // Run Now takes the same lock as the scheduled runs: while another run holds it, Run Now refuses.
        try write("AutoCleanProjects/second/package.json", bytes: 2_000, fill: 57)
        try write("AutoCleanProjects/second/node_modules/y.js", bytes: 800_000, fill: 58)
        try age(projects + "/second", days: 60)
        let secondModules = projects + "/second/node_modules"
        auto.previewing = rule.id
        auto.preview(rule.id)
        try await waitUntil("the second preview", limit: 60) {
            !auto.busy.contains(rule.id) && (auto.previews[rule.id]?.candidates.isEmpty == false)
        }
        guard let held = AppEnvironment.autoCleanLog.lock() else { throw Failure("the run lock is already held") }
        auto.refusal = nil
        auto.runNow(rule.id)
        try await waitUntil("Run Now to refuse", limit: 10) { auto.refusal != nil && !auto.running.contains(rule.id) }
        AppEnvironment.autoCleanLog.unlock(held)
        auto.refusal = nil
        try expect(exists(secondModules), "Run Now moved while another run held the lock")

        // A preview that ends while Run Now still runs does not mark the rule idle.
        let trasherBefore = auto.trasher
        auto.trasher = SlowTrasher(inner: trasherBefore, delay: 4)
        defer { auto.trasher = trasherBefore }
        auto.runNow(rule.id)
        try expect(auto.running.contains(rule.id), "Run Now did not start")
        auto.preview(rule.id)
        try await waitUntil("the preview during the run", limit: 30) { !auto.previewingNow.contains(rule.id) }
        try expect(auto.running.contains(rule.id) && auto.busy.contains(rule.id), "the preview ended the run's busy state")
        try await waitUntil("Run Now to finish", limit: 60) { !auto.busy.contains(rule.id) }
        try expect(!exists(secondModules), "Run Now did not move the old build folder")
    }

    /// Moves to the Trash after a wait, so a test can act while a run is going.
    private struct SlowTrasher: Trasher {
        let inner: any Trasher
        let delay: Double
        func moveToTrash(path: String) throws -> String? {
            Thread.sleep(forTimeInterval: delay)
            return try inner.moveToTrash(path: path)
        }
    }

    private func folderLimitsScenario() async throws {
        let limits = model.folderLimits
        for rule in limits.rules { limits.remove(rule.id) }
        defer {
            for rule in limits.rules { limits.remove(rule.id) }
            model.showFolderLimits = false
        }
        // Standardized, as the rules store them (/private/var is written /var there).
        let folder = DiskScanner.standardize(home + "/Downloads/Flow Limit")
        let installer = folder + "/old-installer.dmg"
        let archive = folder + "/old-archive"
        let photos = folder + "/recent-photos"
        let note = folder + "/new-note.txt"
        let big = folder + "/big-download.bin"
        try write("Downloads/Flow Limit/old-installer.dmg", bytes: 1_000_000, fill: 41)
        try write("Downloads/Flow Limit/old-archive/a.bin", bytes: 1_500_000, fill: 42)
        try write("Downloads/Flow Limit/old-archive/b.bin", bytes: 1_500_000, fill: 43)
        try write("Downloads/Flow Limit/recent-photos/c.bin", bytes: 1_200_000, fill: 44)
        try write("Downloads/Flow Limit/new-note.txt", bytes: 300_000, fill: 45)
        try age(installer, days: 500)
        try age(archive, days: 390)
        try age(photos, days: 2)
        try age(note, days: 1)

        // Library is refused with a reason; a standard folder such as Downloads is accepted.
        let libraryAdded = limits.add(folder: home + "/Library")
        try expect(!libraryAdded && limits.addRefusal != nil,
                   "Library was accepted (added \(libraryAdded), refusal \(limits.addRefusal ?? "none"), rules \(limits.rules.map(\.folderPath)))")
        limits.addRefusal = nil
        try expect(limits.add(folder: home + "/Downloads"), "Downloads was refused: \(limits.addRefusal ?? "")")
        // Rules keep the folder as the system spells it, so the lookups compare with links resolved.
        func ruleAt(_ path: String) -> FolderLimitRule? {
            limits.rules.first { Self.resolved($0.folderPath) == Self.resolved(path) }
        }
        if let added = ruleAt(home + "/Downloads") { limits.remove(added.id) }

        try expect(limits.add(folder: folder), "the folder was refused: \(limits.addRefusal ?? "")")
        guard var rule = ruleAt(folder) else {
            throw Failure("the rule is missing: rules \(limits.rules.map(\.folderPath)), folder \(folder)")
        }
        rule.limitBytes = 4_000_000
        rule.strategy = .oldestTopLevelFirst
        limits.update(rule)
        model.openFolderLimits()
        try await expectSheet("Folder Limits")
        try await waitUntil("the plan of the folder", limit: 60) { limits.plans[rule.id]?.rule.strategy == .oldestTopLevelFirst && !limits.checking.contains(rule.id) }
        func picked(_ id: UUID) -> [String] {
            (limits.plans[id]?.picked ?? []).map { ($0.path.components(separatedBy: "/Flow Limit/").last ?? $0.path) }
        }
        guard let plan = limits.plans[rule.id] else { throw Failure("there is no plan") }
        try expect(plan.isOverLimit && plan.shortfall == 0, "the folder is not over, or cannot be cleaned: \(plan.overBy) over, short \(plan.shortfall)")
        try expect(picked(rule.id) == ["old-installer.dmg", "old-archive"], "oldest top-level picked \(picked(rule.id))")
        try expect(plan.skippedBlocked == 0 && plan.skippedProtected == 0, "something was left alone")

        rule.strategy = .oldestFilesFirst
        limits.update(rule)
        try await waitUntil("the oldest-files plan", limit: 60) { limits.plans[rule.id]?.rule.strategy == .oldestFilesFirst && !limits.checking.contains(rule.id) }
        try expect(picked(rule.id) == ["old-installer.dmg", "old-archive/a.bin"], "oldest files picked \(picked(rule.id))")

        // Settings changed quickly, one look after another: the plan shown is always the one for the last settings,
        // never an older look that finished late.
        for days in [30, 0, 365] {
            var quick = rule
            quick.keepNewerThanDays = days
            limits.update(quick)
        }
        try await waitUntil("the plan after quick changes", limit: 60) { !limits.checking.contains(rule.id) }
        try expect(limits.plans[rule.id]?.rule == limits.rule(rule.id),
                   "the plan is for older settings (keep \(limits.plans[rule.id]?.rule.keepNewerThanDays ?? -1) days)")

        // The clean: back to the oldest top-level plan, confirmed, then moved to the test Trash.
        rule.strategy = .oldestTopLevelFirst
        limits.update(rule)
        try await waitUntil("the oldest top-level plan again", limit: 60) { limits.plans[rule.id]?.rule.strategy == .oldestTopLevelFirst && !limits.checking.contains(rule.id) }
        limits.reviewing = rule.id
        limits.clean(rule.id)
        try await waitUntil("the clean", limit: 60) { limits.cleanPhase == .cleaned }
        guard let report = limits.cleanReport else { throw Failure("the clean made no report") }
        try expect(report.succeeded.count == 2 && report.failed.isEmpty, "the clean moved \(report.succeeded.count), failed \(report.failed.map(\.error))")
        try checkTrashed(report.results)
        try expect(!exists(installer) && !exists(archive), "the planned items are still in the folder")
        try expect(exists(photos) && exists(note), "a recent item was moved")
        try expect(limits.cleanedBytes >= 4_000_000, "the clean freed \(limits.cleanedBytes) bytes")
        limits.showList()
        try await waitUntil("the folder after the clean", limit: 60) { !limits.checking.contains(rule.id) && (limits.usage[rule.id] ?? .max) <= 4_000_000 }
        try expect(limits.plans[rule.id]?.isOverLimit == false, "the folder is still over its limit")

        // The background check: a new file over the limit is told about once, and with clean automatically it moves.
        try write("Downloads/Flow Limit/big-download.bin", bytes: 3_000_000, fill: 46)
        try age(big, days: 60)
        let identifier = FolderLimitWatch.identifierPrefix + rule.id.uuidString
        let noticesBefore = Notices.recorded.filter { $0 == identifier }.count
        _ = await FolderLimitWatch.check()
        try expect(Notices.recorded.filter { $0 == identifier }.count == noticesBefore + 1, "no notice for the file over the limit")
        _ = await FolderLimitWatch.check()
        try expect(Notices.recorded.filter { $0 == identifier }.count == noticesBefore + 1, "the same folder was told twice")

        var automatic = rule
        automatic.autoClean = true
        limits.update(automatic)
        try await waitUntil("the plan with clean automatically", limit: 60) { !limits.checking.contains(rule.id) }
        let cleans = await FolderLimitWatch.check()
        try expect(cleans.count == 1, "the automatic check made \(cleans.count) cleans")
        if let cleaned = cleans.first {
            try checkTrashed(cleaned.results)
            try expect(cleaned.results.map { ($0.path as NSString).lastPathComponent } == ["big-download.bin"], "auto clean moved \(cleaned.results.map(\.path))")
        }
        try expect(!exists(big), "the file over the limit is still in the folder")
        try expect(Notices.recorded.filter { $0 == identifier }.count == noticesBefore + 2, "the automatic clean said nothing")
        let total = try FolderLimitPlanner(policy: AppEnvironment.policy).measure(folder)
        try expect(total <= 4_000_000, "the folder is still \(total) bytes")

        // Compress: the rule zips the file over its limit, checks the archive and deletes the original. The photo is
        // already compressed, so it is never picked.
        let compressFolder = DiskScanner.standardize(home + "/Downloads/Flow Compress")
        try write("Downloads/Flow Compress/session.log", bytes: 2_000_000, fill: 47)
        try write("Downloads/Flow Compress/photo.jpg", bytes: 1_000_000, fill: 48)
        try age(compressFolder + "/session.log", days: 400)
        try age(compressFolder + "/photo.jpg", days: 400)
        try expect(limits.add(folder: compressFolder), "the compress folder was refused: \(limits.addRefusal ?? "")")
        guard var compressRule = ruleAt(compressFolder) else { throw Failure("the compress rule is missing") }
        compressRule.limitBytes = 2_200_000
        compressRule.strategy = .oldestFilesFirst
        compressRule.action = .compress
        compressRule.compressThenDeleteOriginal = true
        limits.update(compressRule)
        try await waitUntil("the compress plan", limit: 60) {
            limits.plans[compressRule.id]?.rule == limits.rule(compressRule.id) && !limits.checking.contains(compressRule.id)
        }
        guard let compressPlan = limits.plans[compressRule.id] else { throw Failure("there is no compress plan") }
        try expect(compressPlan.picked.map { ($0.path as NSString).lastPathComponent } == ["session.log"],
                   "the compress plan picked \(compressPlan.picked.map(\.path))")
        try expect(compressPlan.skippedAlreadyCompressed == 1, "the photo was not skipped: \(compressPlan.skippedAlreadyCompressed)")
        limits.reviewing = compressRule.id
        limits.clean(compressRule.id)
        try await waitUntil("the compress clean", limit: 60) { limits.cleanPhase == .cleaned }
        guard let compressReport = limits.cleanReport else { throw Failure("the compress clean made no report") }
        try expect(compressReport.succeeded.count == 1 && compressReport.failed.isEmpty,
                   "the compress clean failed: \(compressReport.failed.map(\.error))")
        try expect(!exists(compressFolder + "/session.log") && exists(compressFolder + "/session.log.zip"),
                   "the original was not replaced by its archive")
        try expect(exists(compressFolder + "/photo.jpg"), "the photo was touched")
        limits.showList()
        limits.remove(compressRule.id)

        // Delete: the rule removes the file over its limit at once, and nothing reaches the Trash.
        let deleteFolder = DiskScanner.standardize(home + "/Downloads/Flow Delete")
        try write("Downloads/Flow Delete/stale.bin", bytes: 1_500_000, fill: 49)
        try age(deleteFolder + "/stale.bin", days: 300)
        try expect(limits.add(folder: deleteFolder), "the delete folder was refused: \(limits.addRefusal ?? "")")
        guard var deleteRule = ruleAt(deleteFolder) else { throw Failure("the delete rule is missing") }
        deleteRule.limitBytes = 500_000
        deleteRule.strategy = .oldestFilesFirst
        deleteRule.action = .deletePermanently
        limits.update(deleteRule)
        try await waitUntil("the delete plan", limit: 60) {
            limits.plans[deleteRule.id]?.rule == limits.rule(deleteRule.id) && !limits.checking.contains(deleteRule.id)
        }
        try expect(limits.plans[deleteRule.id]?.picked.map { ($0.path as NSString).lastPathComponent } == ["stale.bin"],
                   "the delete plan is wrong")
        limits.reviewing = deleteRule.id
        limits.clean(deleteRule.id)
        try await waitUntil("the delete clean", limit: 60) { limits.cleanPhase == .cleaned }
        guard let deleteReport = limits.cleanReport else { throw Failure("the delete clean made no report") }
        try expect(deleteReport.succeeded.count == 1 && deleteReport.results.allSatisfy { $0.trashedTo == nil },
                   "the delete clean is \(deleteReport.results)")
        try expect(!exists(deleteFolder + "/stale.bin"), "the file is still there after the delete")
        limits.showList()
        limits.remove(deleteRule.id)

        try? FileManager.default.removeItem(atPath: compressFolder)
        try? FileManager.default.removeItem(atPath: deleteFolder)
        try? FileManager.default.removeItem(atPath: folder)
    }

    /// Developer Space: the old project's node_modules is ticked and the recent project is not listed; the virtual
    /// machine is listed but not ticked. Docker, Xcode and Homebrew answer from the fake tools, so no real tool runs.
    /// Cleaning without the confirmation runs nothing. Confirmed, it moves node_modules to the Trash and asks Docker to
    /// prune its unused images, and nothing else. With Docker stopped, Docker's data is not counted at all.
    private func developerSpaceScenario() async throws {
        let space = model.developerSpace
        let runner = AppEnvironment.flowToolRunner
        let oldProject = home + "/Projects/oldsite"
        let recentProject = home + "/Projects/recent"
        let machine = home + "/Parallels/Test.pvm"
        let dfKey = ["--context", AppEnvironment.fakeDockerContext, "system", "df", "--format", "{{json .}}"]
        try write("Projects/oldsite/package.json", bytes: 300, fill: 21)
        try write("Projects/oldsite/node_modules/left-pad/index.js", bytes: 3_000_000, fill: 22)
        try write("Projects/oldsite/node_modules/left-pad/readme.md", bytes: 4_000, fill: 23)
        try age(oldProject, days: 200)
        try write("Projects/recent/package.json", bytes: 300, fill: 24)
        try write("Projects/recent/node_modules/left-pad/index.js", bytes: 2_000_000, fill: 25)
        try write("Parallels/Test.pvm/disk.hdd", bytes: 1_500_000, fill: 26)
        try age(machine, days: 240)
        defer {
            // The recent project is the test's own; it is removed so the sandbox stays small.
            try? FileManager.default.removeItem(atPath: recentProject)
            space.rootsOverride = nil
        }
        try expect(runner != nil, "the flow test has no fake tools")

        space.rootsOverride = [home + "/Projects"]
        model.openDeveloperSpace()
        try await expectSheet("Developer Space")
        try await waitUntil("the sections to load", limit: 60) { space.loading.isEmpty }
        try expect(space.projects.map(\.path) == [oldProject], "the projects are \(space.projects.map(\.path))")
        guard let project = space.projects.first, let modules = project.outputs.first(where: { $0.kind == .nodeModules }) else {
            throw Failure("node_modules is not listed")
        }
        try expect(project.markers == [.node], "the markers are \(project.markers)")
        try expect(space.selectedOutputs == [modules.path], "ticked: \(space.selectedOutputs)")

        guard case .ready(let usage)? = space.docker else { throw Failure("Docker is \(String(describing: space.docker))") }
        try expect(usage.row(.images)?.reclaimable == 2_100_000_000 && usage.row(.buildCache)?.totalCount == 22,
                   "Docker rows are \(usage.rows)")
        try expect(space.selectedDocker == [.unusedImages, .buildCache], "ticked Docker: \(space.selectedDocker)")
        guard case .ready(let devices)? = space.unavailable, devices.count == 1 else {
            throw Failure("simulators are \(String(describing: space.unavailable))")
        }
        try expect(!space.removeUnavailable, "the unavailable simulators are ticked")
        guard case .ready(let brew)? = space.homebrew, brew.items.count == 1 else {
            throw Failure("Homebrew is \(String(describing: space.homebrew))")
        }
        try expect(space.machines.map(\.path) == [machine], "the machines are \(space.machines.map(\.path))")
        try expect(space.selectedMachines.isEmpty, "a virtual machine is ticked")

        // Clean Up without the confirmation does nothing, in the model as well as in the sheet.
        space.clean()
        try expect(space.cleanPhase == .idle && exists(modules.path), "clean ran without the confirmation")
        try expect((runner?.calls ?? []).allSatisfy { !$0.key.contains(" prune") }, "a prune ran without the confirmation")

        // The choices for the run: node_modules (ticked by default) and Docker's unused images only, so two items.
        space.selectedDocker = [.unusedImages]
        try expect(space.selectedCount == 2, "\(space.selectedCount) items are ticked")
        space.askToClean()
        try expect(space.isConfirming, "the confirmation did not open")
        space.clean()
        try await waitUntil("the clean", limit: 60) { space.cleanPhase == .done }
        guard let report = space.trashReport else { throw Failure("the clean left no report") }
        try expect(report.results.map(\.path) == [modules.path], "the Trash got \(report.results.map(\.path))")
        try checkTrashed(report.results)
        try expect(report.freedBytes > 0, "the Trash step freed nothing")
        try expect(space.freedBytes == report.freedBytes + 2_100_000_000,
                   "freed \(space.freedBytes): the Trash freed \(report.freedBytes), Docker reported 2.1GB")
        try expect(space.failures.isEmpty, "the clean said \(space.failures)")
        try expect(exists(recentProject + "/node_modules") && exists(machine), "something else was moved")

        let calls = runner?.calls.map(\.key) ?? []
        try expect(calls.contains("docker --context desktop-linux image prune -a -f"), "the Docker images were not pruned: \(calls)")
        let removals = calls.filter { call in
            call.contains(" prune") || call.contains(" delete") || (call.hasPrefix("brew cleanup") && !call.hasSuffix("--dry-run"))
        }
        try expect(removals == ["docker --context desktop-linux image prune -a -f"], "other removals ran: \(removals)")
        space.showList()
        try await waitUntil("the sections to load again", limit: 60) { space.loading.isEmpty }
        try expect(space.projects.isEmpty, "the cleaned project is still listed")

        // With Docker stopped, its data is not counted, not ticked and not removed.
        runner?.setReply(FakeToolRunner.reply("Cannot connect to the Docker daemon", status: 1), executable: "docker", dfKey)
        defer { runner?.setReply(AppEnvironment.fakeToolReplies["docker --context desktop-linux system df --format {{json .}}"],
                                 executable: "docker", dfKey) }
        space.find()
        try await waitUntil("the sections to load with Docker stopped", limit: 60) { space.loading.isEmpty }
        try expect(space.docker == .notRunning, "Docker is \(String(describing: space.docker))")
        try expect(space.activeDocker.isEmpty && space.selectedCount == 0, "stopped Docker is counted: \(space.selectedCount)")
        try expect(!space.canClean, "Clean Up is offered with nothing to remove")
    }

    /// Sets the files and folders under `path` to be `days` old, so they count as untouched.
    private func age(_ path: String, days: Double) throws {
        let date = Date().addingTimeInterval(-days * 86_400)
        let fm = FileManager.default
        for item in [path] + (fm.subpaths(atPath: path) ?? []).map({ path + "/" + $0 }) {
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: item)
        }
    }

    /// The background check measures the junk and keeps its summary in the test's settings.
    private func automaticCheckScenario() async throws {
        try makeJunk()
        let check = model.autoCheck
        check.check()
        try expect(check.isChecking, "the check did not start")
        try await waitUntil("the check", limit: 60) { !check.isChecking }
        guard let summary = check.summary else { throw Failure("there is no summary") }
        let safe = JunkSummary.safeItems(check.findings)
        try expect(Set(safe.map(\.path)) == [cachePath, logPath], "Quick Clean would move \(safe.map(\.path))")
        try expect(summary.totalBytes == safe.reduce(0) { $0 + $1.bytes } && summary.totalBytes > 0,
                   "the summary says \(summary.totalBytes) bytes")
        try expect(Set(summary.parts.map(\.category)) == [.caches, .logs], "the summary has \(summary.parts.map(\.category))")
        try expect(check.reclaimable == summary.totalBytes, "the menu bar would show \(check.reclaimable)")
        guard let data = AppEnvironment.defaults.data(forKey: AutoCheckSettings.summaryKey),
              let saved = try? JSONDecoder().decode(JunkSummary.self, from: data) else { throw Failure("the summary was not saved") }
        try expect(saved == summary, "the saved summary differs")
    }

    /// Quick Clean in the menu bar popover: confirm, then move only the safe junk.
    private func quickCleanScenario() async throws {
        let check = model.autoCheck
        if check.findings.isEmpty {
            try makeJunk()
            check.check()
            try await waitUntil("the check", limit: 60) { !check.isChecking }
        }
        let items = Set(check.quickCleanItems.map(\.path))
        try expect(items == [cachePath, logPath], "Quick Clean would move \(items.sorted())")
        let popover = NSWindow(contentViewController: NSHostingController(
            rootView: MenuBarView().environment(model).environment(MenuBarDiskModel())))
        popover.isReleasedWhenClosed = false
        popover.makeKeyAndOrderFront(nil)
        defer { popover.close() }
        try? await Task.sleep(for: .milliseconds(500))

        check.askToClean()
        try expect(check.phase == .confirming, "Quick Clean did not ask first")
        check.cancelClean()
        try expect(check.phase == .idle && exists(cachePath), "Cancel did not cancel")
        check.askToClean()
        check.clean()
        try await waitUntil("Quick Clean", limit: 30) { check.phase == .done }
        guard let report = check.report else { throw Failure("no report") }
        try expect(Set(report.results.map(\.path)) == items, "moved: \(report.results.map(\.path))")
        try checkTrashed(report.results)
        try expect(exists(archivePath), "Quick Clean moved the Xcode archive")
        try expect(check.reclaimable == 0, "the menu bar still shows \(check.reclaimable) bytes")
        check.dismissResult()
        try expect(check.phase == .idle, "Done did not go back to the summary")
    }

    /// Disk Health reads the disks of this Mac. It only looks.
    private func diskHealthScenario() async throws {
        let health = model.diskHealth
        model.openDiskHealth()
        try await expectSheet("Disk Health")
        try await waitUntil("the disk reports", limit: 90) { health.phase == .ready }
        try expect(!health.reports.isEmpty, "no disks were read")
        try expect(health.overall != nil, "no overall verdict")
    }

    /// Find in scan searches the shown scan: a name finds a file made for the check, a kind narrows the search, and
    /// clearing it leaves the results. The file is made here and the scan is read again, so no earlier scenario's
    /// clean-up can have removed it.
    private func findInScanScenario() async throws {
        let fixture = try sandboxed(home + "/Movies/find fixture.mov")
        defer { try? FileManager.default.removeItem(atPath: fixture) }
        try write("Movies/find fixture.mov", bytes: 2_000_000, fill: 41)
        model.scan(path: home, useCache: false)
        try await waitUntil("the scan with the fixture", limit: 60) {
            if case .ready = model.state { return !model.isRefreshing }
            return false
        }
        let tree = try self.tree
        let find = model.find
        find.criteria.text = "find fixture"
        find.refresh(tree: tree)
        try await waitUntil("the search for the fixture", limit: 20) { find.results(in: tree) != nil && !find.isSearching }
        let names = find.results(in: tree)?.matches.map { tree.name($0) } ?? []
        try expect(names == ["find fixture.mov"], "the search for the fixture found \(names)")

        find.criteria.kind = .video
        find.refresh(tree: tree)
        try await waitUntil("the search with the video kind", limit: 20) { find.results(in: tree) != nil && !find.isSearching }
        let videos = find.results(in: tree)?.matches.map { tree.name($0) } ?? []
        try expect(videos == ["find fixture.mov"], "the video search found \(videos)")

        find.clear()
        try expect(!find.isActive && find.results(in: tree) == nil, "clearing the search left results behind")
    }

    /// The space report of the sandbox scan is one self-contained HTML file. It shows the Movies folder as ~/Movies
    /// (the sandbox home is hidden with the user name), has no scripts or links, and is written without a save panel.
    private func spaceReportScenario() async throws {
        let tree = try self.tree
        let url = URL(fileURLWithPath: state + "/space-report.html")
        let source = SpaceReportExporter.Source(tree: tree, disk: model.diskOverview.space,
                                                diskName: model.diskOverview.volumeName,
                                                isWholeDisk: model.diskOverview.isWholeDisk, scannedAt: model.scannedAt)
        try await SpaceReportExporter.write(source, options: SpaceReportExporter.options(hideUserName: true), to: url)
        let html = try String(contentsOf: url, encoding: .utf8)
        try expect(html.hasPrefix("<!DOCTYPE html>"), "the report does not start with the HTML doctype")
        try expect(html.contains("<table") && html.contains("<svg"), "the report has no tables or charts")
        let movies = "<td class=\"path\" dir=\"ltr\"><bdi>~</bdi>/<bdi>Movies</bdi></td>"
        try expect(html.contains(movies), "the report has no row for ~/Movies")
        try expect(!html.contains(home), "the report shows the sandbox home path")
        try expect(!html.contains("<script") && !html.contains("http"), "the report has a script or a URL")
    }

    /// Export as CSV writes a header and a row for each item of the open folder, and with depth 2 the items inside.
    private func csvScenario() async throws {
        let tree = try self.tree
        model.go(to: ScanTree.root)
        let url = URL(fileURLWithPath: state + "/export.csv")
        try await CSVExporter.write(tree: tree, folder: model.currentFolder, depth: 1, to: url)
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
        let children = tree.children(ScanTree.root).filter { !tree.flags($0).contains(.removed) }
        try expect(lines.first == CSV.line(TreeCSV.header), "the header is \(lines.first ?? "missing")")
        try expect(lines.count == children.count + 1, "\(lines.count - 1) rows for \(children.count) items")
        let movies = try node(home + "/Movies")
        let row = lines.first { $0.hasPrefix(home + "/Movies,") }?.split(separator: ",").map(String.init) ?? []
        try expect(row.count >= 5 && row[1] == "Movies" && row[2] == "folder" && row[4] == String(tree.size(movies)),
                   "the Movies row is \(row)")

        try await CSVExporter.write(tree: tree, folder: ScanTree.root, depth: 2, to: url)
        let deeper = try String(contentsOf: url, encoding: .utf8).split(separator: "\n").count
        let inside = children.filter { tree.kind($0) == .directory }
            .reduce(0) { $0 + tree.children($1).filter { !tree.flags($0).contains(.removed) }.count }
        try expect(deeper == children.count + inside + 1, "depth 2 wrote \(deeper - 1) rows, expected \(children.count + inside)")
    }

    /// A click on the "can be freed" notice opens the main window with Smart Clean, with the menu bar icon hidden and
    /// the window closed; one on the failing disk notice opens Disk Health on a minimized window.
    private func notificationScenario() async throws {
        try expect(AppDelegate.route(forNotification: LowSpaceNotifier.reclaimableIdentifier) == .smartClean, "wrong route")
        try expect(AppDelegate.route(forNotification: DiskHealthNotifier.identifier) == .diskHealth, "wrong route")
        try expect(AppDelegate.route(forNotification: LowSpaceNotifier.requestIdentifier) == .main, "wrong route")
        AppEnvironment.defaults.set(false, forKey: MenuBarSettings.key)
        defer { AppEnvironment.defaults.set(true, forKey: MenuBarSettings.key) }
        try expect(!MenuBarSettings.isShown, "the menu bar icon is still on")
        try? await Task.sleep(for: .milliseconds(500))

        guard let window = mainWindow else { throw Failure("there is no main window") }
        window.close()
        try await waitUntil("the main window to close", limit: 5) { mainWindow == nil }
        MainWindow.show(AppDelegate.route(forNotification: LowSpaceNotifier.reclaimableIdentifier))
        try await waitUntil("a new main window", limit: 10) { mainWindow != nil }
        try expect(model.showSmartClean, "Smart Clean was not opened")
        try await expectSheet("Smart Clean")
        say("flow: note notification-route: window \(mainWindow?.identifier?.rawValue ?? "?")")
        try await waitUntil("Smart Clean to settle", limit: 60) { !model.smartClean.isBusy }
        await closeSheets()

        guard let reopened = mainWindow else { throw Failure("the main window went away") }
        reopened.miniaturize(nil)
        try await waitUntil("the window to minimize", limit: 10) { reopened.isMiniaturized }
        MainWindow.show(AppDelegate.route(forNotification: DiskHealthNotifier.identifier))
        do {
            try await waitUntil("the window to come back", limit: 10) { !reopened.isMiniaturized && reopened.isVisible }
        } catch {
            let windows = NSApp.windows.map { "\($0.identifier?.rawValue ?? "-") visible \($0.isVisible) mini \($0.isMiniaturized)" }
            throw Failure("\(error); active \(NSApp.isActive), hidden \(NSApp.isHidden), Disk Health asked \(model.showDiskHealth), windows \(windows)")
        }
        try expect(model.showDiskHealth, "Disk Health was not opened")
        try await expectSheet("Disk Health")
        try expect(NSApp.windows.filter { $0.isVisible && $0.identifier?.rawValue.hasPrefix("main") == true }.count == 1,
                   "a second main window opened")
        try await waitUntil("Disk Health to settle", limit: 60) { !model.diskHealth.isBusy }
    }

    /// A Settings toggle, pressed in the real Settings window, is kept in the test's settings and read by the app;
    /// the real settings stay as they were.
    private func settingsScenario() async throws {
        let defaults = AppEnvironment.defaults
        let key = AutoCheckSettings.showAmountKey
        let realBefore = UserDefaults.standard.object(forKey: key) as? Bool
        let realIntervalBefore = UserDefaults.standard.string(forKey: AutoCheckSettings.intervalKey)
        let before = defaults.object(forKey: key) as? Bool ?? true

        AppEnvironment.defaults.set(AlertSettingsView.Tab.general.rawValue, forKey: AlertSettingsView.tabKey)
        let settings = try await openSettings()
        defer { settings.close() }
        try? await Task.sleep(for: .seconds(1))
        let title = String(localized: "Show what can be freed next to the icon")
        let controls = Self.controls(in: settings.contentView)
        say("flow: note settings: controls \(controls.map { "\(type(of: $0))\(($0 as? NSButton).map { " '\($0.title)'" } ?? "")" })")
        if let toggle = Self.findElement(role: .checkBox, title: title, in: settings) {
            _ = (toggle as AnyObject).accessibilityPerformPress?()
            try await waitUntil("the toggle to be kept", limit: 5) { defaults.object(forKey: key) as? Bool == !before }
            say("flow: note settings: pressed the toggle in the Settings window")
        } else if let button = controls.compactMap({ $0 as? NSButton }).first(where: { $0.title == title }) {
            button.performClick(nil)
            try await waitUntil("the toggle to be kept", limit: 5) { defaults.object(forKey: key) as? Bool == !before }
            say("flow: note settings: clicked the toggle in the Settings window")
        } else if let toggle = Self.switches(in: controls).dropFirst().first {
            // The General tab's switches, top to bottom: the menu bar icon, then what can be freed next to it.
            toggle.state = toggle.state == .on ? .off : .on
            toggle.sendAction(toggle.action, to: toggle.target)
            try await waitUntil("the switch to be kept", limit: 5) { defaults.object(forKey: key) as? Bool == !before }
            say("flow: note settings: flipped the switch in the Settings window")
        } else {
            defaults.set(!before, forKey: key)
            say("flow: note settings: the toggle was not reachable through accessibility; set through the settings store")
        }
        let reread = UserDefaults(suiteName: AppEnvironment.flowDefaultsSuite)?.object(forKey: key) as? Bool
        try expect(reread == !before, "a fresh read of the settings says \(String(describing: reread))")

        defaults.set(AutoCheckInterval.daily.rawValue, forKey: AutoCheckSettings.intervalKey)
        try expect(AutoCheckSettings.interval == .daily, "the check interval reads as \(AutoCheckSettings.interval)")
        AppEnvironment.defaults.set(AlertSettingsView.Tab.checks.rawValue, forKey: AlertSettingsView.tabKey)
        try? await Task.sleep(for: .seconds(1))
        try expect(settings.isVisible, "the Settings window closed on the Checks tab")
        try expect(UserDefaults.standard.object(forKey: key) as? Bool == realBefore, "the real settings were changed")
        try expect(UserDefaults.standard.string(forKey: AutoCheckSettings.intervalKey) == realIntervalBefore,
                   "the real check interval was changed")
    }

    /// Opens Settings through the RoomyDisk menu, as a click on Settings… does.
    private func openSettings() async throws -> NSWindow {
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        guard let menu = NSApp.mainMenu?.items.first?.submenu,
              let index = menu.items.firstIndex(where: { $0.keyEquivalent == "," }) else { throw Failure("no Settings menu item") }
        menu.performActionForItem(at: index)
        var found: NSWindow?
        try await waitUntil("the Settings window", limit: 10) {
            found = NSApp.windows.first {
                $0.isVisible && (!before.contains(ObjectIdentifier($0)) || $0.identifier?.rawValue.contains("Settings") == true)
            }
            return found != nil
        }
        return found!
    }

    /// Every control in a view, depth first.
    private static func controls(in view: NSView?) -> [NSControl] {
        guard let view else { return [] }
        var found: [NSControl] = []
        if let control = view as? NSControl { found.append(control) }
        for child in view.subviews { found += controls(in: child) }
        return found
    }

    /// The switches among `controls`, top to bottom in their window.
    private static func switches(in controls: [NSControl]) -> [NSSwitch] {
        let switches = controls.compactMap { $0 as? NSSwitch }
        return switches.sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
    }

    /// Looks through a window's accessibility elements for a control with this role and title.
    private static func findElement(role: NSAccessibility.Role, title: String, in window: NSWindow) -> Any? {
        var queue: [Any] = [window]
        var seen = 0
        while !queue.isEmpty && seen < 5_000 {
            let element = queue.removeFirst() as AnyObject
            seen += 1
            let elementRole = element.accessibilityRole?() ?? nil
            let label = (element.accessibilityLabel?() ?? nil) ?? (element.accessibilityTitle?() ?? nil)
            if elementRole == role && label == title { return element }
            queue.append(contentsOf: (element.accessibilityChildren?() ?? nil) ?? [])
        }
        return nil
    }

    /// The app is translated: in Vietnamese (`-AppleLanguages (vi)`) known strings come out in Vietnamese; in
    /// English every language has them.
    private func localizationScenario() async throws {
        let language = Bundle.main.preferredLocalizations.first ?? ""
        say("flow: note localization: running in \(language)")
        let keychainReason = AppEnvironment.policy.verdict(for: keychainPath + "/login.keychain-db").message
        let caches = await JunkFinder(homePath: home).find().first { $0.id == "caches" }?.title
        if language == "vi" {
            let checks: [(String?, String)] = [
                (ContentTab.files.label, "Tệp lớn nhất"),
                (String(localized: "Move to Trash"), "Chuyển vào Thùng rác"),
                (String(localized: "Smart Clean"), "Dọn dẹp thông minh"),
                (AgeFilter.month.label, "Cũ hơn 30 ngày"),
                (keychainReason, "Chuỗi khóa lưu mật khẩu của bạn."),
                (caches, "Bộ nhớ đệm ứng dụng"),
            ]
            for (shown, wanted) in checks {
                try expect(shown == wanted, "\"\(shown ?? "nil")\" should be \"\(wanted)\"")
            }
        } else {
            try expect(ContentTab.files.label == "Biggest Files", "English shows \(ContentTab.files.label)")
            try expect(keychainReason == "Keychains hold your passwords.", "English shows \(keychainReason ?? "nil")")
            let keys = ["Biggest Files", "Move to Trash", "Smart Clean", "Keychains hold your passwords.", "App caches", "Can be freed",
                        "Safe to remove", "Space Freed", "Usage History", "Xcode build data"]
            for code in ["vi", "es", "de", "fr", "ja", "zh-Hans"] {
                guard let path = Bundle.main.path(forResource: code, ofType: "lproj"), let bundle = Bundle(path: path) else {
                    throw Failure("there is no \(code).lproj in the app")
                }
                for key in keys where bundle.localizedString(forKey: key, value: "\u{1}", table: nil) == "\u{1}" {
                    throw Failure("\(code) has no translation of \"\(key)\"")
                }
            }
        }
    }

    // MARK: Helpers

    private func say(_ line: String) {
        print(line)
        fflush(stdout)
    }

    /// The length of one file, or 0 when it is not there.
    private static func fileSize(_ path: String) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// The space the files under `path` take, added up directly from the disk.
    private static func allocatedBytes(under path: String) -> Int64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let walker = FileManager.default.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: keys)
        else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walker {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}

/// Says the files under one folder are uploaded cloud files with a local copy, and nothing else is a cloud file.
private struct FlowCloudStatus: CloudStatusReading {
    let uploadedUnder: String

    func status(of path: String) -> CloudStatus {
        guard path.hasPrefix(uploadedUnder + "/") else { return CloudStatus() }
        return CloudStatus(isCloudItem: true, download: .current, isUploaded: true, isUploading: false, hasConflicts: false)
    }
}

/// Notes which local copies would be removed, and changes nothing.
private final class FlowEvictor: CloudEvicting, @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []
    var evicted: [String] { lock.withLock { paths } }

    func evict(_ path: String) throws {
        lock.withLock { paths.append(path) }
    }
}
