import Foundation

// MARK: Simulators and emulators

/// What `xcrun simctl` says about the simulator devices right now.
public struct SimulatorStatus: Sendable, Equatable {
    /// Devices Xcode can no longer use (their runtime is gone), by UDID.
    public var unavailable: Set<String>
    /// Devices that are running (any state but Shutdown), by UDID.
    public var booted: Set<String>

    public init(unavailable: Set<String>, booted: Set<String>) {
        self.unavailable = unavailable
        self.booted = booted
    }

    /// Asks `xcrun simctl list devices -j`. Nil when developer tools are not installed or the list cannot be read.
    /// A device counts as unavailable only when `simctl` says so and its runtime is not installed at all: a runtime
    /// whose disk image is merely not mounted right now (after an update) still counts as installed.
    public static func query(_ space: XcodeSimulatorSpace) -> SimulatorStatus? {
        guard toolsAvailable(space),
              let output = space.runner.run(XcodeSimulatorSpace.xcrunPath, ["simctl", "list", "devices", "-j"], timeout: 60),
              output.status == 0, let root = XcodeSimulatorSpace.jsonObject(output.stdout),
              let groups = root["devices"] as? [String: Any],
              let installed = installedRuntimes(space) else { return nil }
        var status = SimulatorStatus(unavailable: [], booted: [])
        for (runtime, value) in groups {
            for case let entry as [String: Any] in (value as? [Any] ?? []) {
                guard let udid = (entry["udid"] as? String)?.uppercased(), !udid.isEmpty else { continue }
                // A device the list does not plainly call available is treated as available: never taken.
                if entry["isAvailable"] as? Bool == false, !installed.contains(runtime) { status.unavailable.insert(udid) }
                if (entry["state"] as? String) != "Shutdown" { status.booted.insert(udid) }
            }
        }
        return status
    }

    /// Every runtime identifier `simctl` knows: the runtimes it lists, and the runtime disk images (Xcode 15 and
    /// later), mounted or not. Nil when the runtime list cannot be read.
    static func installedRuntimes(_ space: XcodeSimulatorSpace) -> Set<String>? {
        guard let output = space.runner.run(XcodeSimulatorSpace.xcrunPath, ["simctl", "list", "runtimes", "-j"], timeout: 60),
              output.status == 0, let root = XcodeSimulatorSpace.jsonObject(output.stdout),
              let runtimes = root["runtimes"] as? [[String: Any]] else { return nil }
        var identifiers = Set(runtimes.compactMap { $0["identifier"] as? String })
        // Older Xcode has no `simctl runtime`; then the list above is all there is.
        if let images = space.runner.run(XcodeSimulatorSpace.xcrunPath, ["simctl", "runtime", "list", "-j"], timeout: 60),
           images.status == 0, let all = XcodeSimulatorSpace.jsonObject(images.stdout) {
            for case let image as [String: Any] in all.values {
                if let identifier = image["runtimeIdentifier"] as? String { identifiers.insert(identifier) }
            }
        }
        return identifiers
    }

    /// `xcrun --find simctl` once per launch: the tools do not go away while RoomyDisk runs often enough to ask
    /// before every item.
    private static let found = FoundFlag()
    private final class FoundFlag: @unchecked Sendable {
        let lock = NSLock()
        var value = false
    }

    static func toolsAvailable(_ space: XcodeSimulatorSpace) -> Bool {
        found.lock.lock()
        let known = found.value
        found.lock.unlock()
        if known { return true }
        guard space.isAvailable() else { return false }
        found.lock.lock()
        found.value = true
        found.lock.unlock()
        return true
    }
}

/// The command lines of the running processes, from `ps`.
public enum RunningProcesses {
    /// Nil when `ps` cannot be run.
    public static func commands(runner: any ToolRunning = SystemToolRunner()) -> [String]? {
        guard let output = runner.run("/bin/ps", ["-axww", "-o", "command="], timeout: 10), output.status == 0 else { return nil }
        return String(decoding: output.stdout, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    /// True when `line` holds `part` followed by a space or the end: paths may hold spaces (Xcode 16.app), so the
    /// whole command line is searched rather than its first word.
    static func mentions(_ line: String, _ part: String) -> Bool {
        var rest = line[...]
        while let range = rest.range(of: part) {
            if range.upperBound == rest.endIndex || rest[range.upperBound] == " " { return true }
            rest = rest[range.upperBound...]
        }
        return false
    }

    /// True when Xcode or the Simulator app is open: they may be using a simulator's files.
    static func xcodeOrSimulatorRunning(_ commands: [String]) -> Bool {
        commands.contains { line in
            mentions(line, ".app/Contents/MacOS/Xcode") || mentions(line, "Simulator.app/Contents/MacOS/Simulator")
        }
    }

    /// True when any simulator runs, with or without Xcode (`simctl boot`, CI, Flutter): each has a launchd_sim.
    static func simulatorRunning(_ commands: [String]) -> Bool {
        commands.contains { $0.contains("/launchd_sim") || $0.hasPrefix("launchd_sim") }
    }

    /// The Android emulator processes (the emulator itself and its QEMU engine).
    static func emulatorCommands(_ commands: [String]) -> [String] {
        commands.filter { line in
            line.contains("/qemu-system-") || line.hasPrefix("qemu-system-") || mentions(line, "/emulator")
                || line.contains("/emulator64-") || line.contains("/emulator/emulator")
        }
    }

    /// The AVD a running emulator command names (`-avd Pixel_7` or `@Pixel_7`), or nil when it names none.
    static func avdName(in command: String) -> String? {
        let words = command.split(separator: " ").map(String.init)
        if let index = words.firstIndex(of: "-avd"), index + 1 < words.count { return words[index + 1] }
        return words.first { $0.hasPrefix("@") && $0.count > 1 }.map { String($0.dropFirst()) }
    }
}

/// What is running when a plan is made, so one plan asks `simctl` and `ps` once rather than for every item.
struct DeviceSnapshot: Sendable {
    var simulators: SimulatorStatus?
    var processes: [String]?
}

/// The checks of the simulator and emulator presets, run when an item is planned and again right before it moves.
enum DeviceGuard {
    static let lockNameKept = "multiinstance.lock"

    /// Why the simulator folder at `path` (found in `root`) must be left alone, nil when it may go, or `.ignore` when it
    /// is a simulator Xcode can still use.
    static func simulatorVerdict(path: String, root: String, snapshot: DeviceSnapshot) -> AutoCleanPlanner.Verdict? {
        guard let processes = snapshot.processes else {
            return .skip(String(localized: "RoomyDisk cannot see which apps are running, so simulators are left alone."))
        }
        if RunningProcesses.xcodeOrSimulatorRunning(processes) {
            return .skip(String(localized: "Xcode or Simulator is open. Simulators are cleaned when both are closed."))
        }
        guard (root as NSString).lastPathComponent == "Devices" else {
            // The caches serve the simulators that run: only while none does.
            guard let status = snapshot.simulators else {
                return .skip(String(localized: "Xcode's simulator tool cannot be asked which simulators are unused."))
            }
            if !status.booted.isEmpty || RunningProcesses.simulatorRunning(processes) {
                return .skip(String(localized: "A simulator is running. Simulator caches are cleaned when none is."))
            }
            return nil
        }
        let udid = (path as NSString).lastPathComponent.uppercased()
        guard UUID(uuidString: udid) != nil else {
            return .ignore(String(localized: "This is not a simulator."))
        }
        guard let status = snapshot.simulators else {
            return .skip(String(localized: "Xcode's simulator tool cannot be asked which simulators are unused."))
        }
        guard status.unavailable.contains(udid) else {
            return .ignore(String(localized: "Xcode can still use this simulator."))
        }
        if status.booted.contains(udid) { return .skip(String(localized: "This simulator is running.")) }
        return nil
    }

    /// Why the Android emulator folder at `path` (found in `root`) must be left alone, or nil when it may go.
    static func emulatorVerdict(path: String, root: String, snapshot: DeviceSnapshot) -> AutoCleanPlanner.Verdict? {
        guard let processes = snapshot.processes else {
            return .skip(String(localized: "RoomyDisk cannot see which apps are running, so emulators are left alone."))
        }
        let emulators = RunningProcesses.emulatorCommands(processes)
        guard (root as NSString).lastPathComponent == "avd" else {
            // The emulator's cache: only while no emulator runs.
            return emulators.isEmpty ? nil : .skip(String(localized: "An Android emulator is running."))
        }
        let folderName = (path as NSString).lastPathComponent
        guard folderName.hasSuffix(".avd"), folderName.count > 4 else {
            return .ignore(String(localized: "This is not an Android virtual device."))
        }
        let name = String(folderName.dropLast(4))
        guard iniPath(forAVD: path, root: root) != nil else {
            return .skip(String(localized: "Its .ini file is missing or points elsewhere, so this is left alone."))
        }
        // A running emulator that does not say which device it runs could be running this one.
        for command in emulators {
            guard let running = RunningProcesses.avdName(in: command) else {
                return .skip(String(localized: "An Android emulator is running."))
            }
            if running == name { return .skip(String(localized: "This emulator is running.")) }
        }
        if isInUse(avdPath: path) { return .skip(String(localized: "This emulator is in use.")) }
        return nil
    }

    /// The `<name>.ini` beside an `.avd` folder, when it names that folder (by `path=` or `path.rel=`).
    static func iniPath(forAVD avdPath: String, root: String) -> String? {
        let folderName = (avdPath as NSString).lastPathComponent
        let ini = DiskScanner.join(root, String(folderName.dropLast(4)) + ".ini")
        guard let entry = DirectoryReader.entry(atPath: ini), entry.kind == .file,
              let text = try? String(contentsOfFile: ini, encoding: .utf8) else { return nil }
        let real = SafetyPolicy.realPath(avdPath) ?? avdPath
        var values: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2 { values[parts[0]] = parts[1] }
        }
        // The emulator goes by path= when there is one: then it alone decides.
        if let path = values["path"] {
            return (SafetyPolicy.realPath(path) ?? path) == real ? ini : nil
        }
        if let relative = values["path.rel"], relative == folderName || relative.hasSuffix("/" + folderName) { return ini }
        return nil
    }

    /// True while an emulator holds the device: it leaves `.lock` files (such as hardware-qemu.ini.lock) inside while
    /// it runs, and keeps multiinstance.lock locked.
    static func isInUse(avdPath: String) -> Bool {
        for entry in DirectoryReader.list(path: avdPath) ?? [] where entry.name.hasSuffix(".lock") && entry.name != lockNameKept {
            return true
        }
        let kept = DiskScanner.join(avdPath, lockNameKept)
        guard FileManager.default.fileExists(atPath: kept) else { return false }
        let fd = open(kept, O_RDONLY)
        guard fd >= 0 else { return true }
        defer { close(fd) }
        guard flock(fd, LOCK_SH | LOCK_NB) == 0 else { return true }
        flock(fd, LOCK_UN)
        return false
    }
}
