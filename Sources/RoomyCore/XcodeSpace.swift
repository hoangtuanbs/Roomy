import Foundation

/// An iOS, tvOS, watchOS or visionOS simulator that Xcode can no longer use, such as one whose runtime was removed.
public struct SimulatorDevice: Sendable, Equatable, Identifiable {
    public var id: String { udid }
    public let name: String
    public let udid: String
    /// The runtime identifier the device was made for, such as `com.apple.CoreSimulator.SimRuntime.iOS-17-0`.
    public let runtimeIdentifier: String
    /// The folder that holds the device's data: `~/Library/Developer/CoreSimulator/Devices/<udid>`.
    public let dataPath: String
    /// Space the device's data takes on disk, in bytes.
    public let bytes: Int64

    public init(name: String, udid: String, runtimeIdentifier: String, dataPath: String, bytes: Int64) {
        self.name = name
        self.udid = udid
        self.runtimeIdentifier = runtimeIdentifier
        self.dataPath = dataPath
        self.bytes = bytes
    }
}

/// A simulator runtime, such as iOS 17.5, with what it takes and whether it can be removed.
public struct SimulatorRuntime: Sendable, Equatable, Identifiable {
    public var id: String { identifier }
    /// The runtime identifier, such as `com.apple.CoreSimulator.SimRuntime.iOS-17-5`.
    public let identifier: String
    /// The name to show, such as "iOS 17.5".
    public let name: String
    public let version: String
    public let build: String?
    public let platformIdentifier: String?
    public let bytes: Int64
    /// The state Xcode reports, such as "Ready".
    public let state: String?
    /// Whether Xcode says the runtime may be deleted.
    public let isDeletable: Bool
    /// At least one simulator device still uses this runtime.
    public let isInUse: Bool
    /// Not in use, and older than the newest runtime for the same platform.
    public let isOld: Bool

    public init(identifier: String, name: String, version: String, build: String?, platformIdentifier: String?,
                bytes: Int64, state: String?, isDeletable: Bool, isInUse: Bool, isOld: Bool) {
        self.identifier = identifier
        self.name = name
        self.version = version
        self.build = build
        self.platformIdentifier = platformIdentifier
        self.bytes = bytes
        self.state = state
        self.isDeletable = isDeletable
        self.isInUse = isInUse
        self.isOld = isOld
    }

    /// Safe to offer for deletion: old, unused, and allowed by Xcode.
    public var canDelete: Bool { isOld && isDeletable && !isInUse }
}

/// Lists and removes unavailable simulators and old simulator runtimes through `xcrun simctl`.
///
/// Nothing runs unless the Xcode command-line tools or Xcode are installed in a standard place and `simctl` is
/// found. Tests and the flow test pass a `FakeToolRunner`.
///
/// Note: simulators and runtimes are removed by `simctl` itself, not moved to the Trash, so the UI must confirm
/// before calling the delete methods.
public struct XcodeSimulatorSpace: Sendable {
    public let home: String
    public let runner: any ToolRunning
    let exists: @Sendable (String) -> Bool
    /// Where a symbolic link points, or nil when the path is not a link. Read from the disk unless a test or the flow
    /// test passes its own.
    let linkTarget: @Sendable (String) -> String?

    static let xcrunPath = "/usr/bin/xcrun"
    /// The link that names the selected developer folder. When it exists, its target must exist too.
    static let selectLinkPath = "/var/db/xcode_select_link"
    /// Folders that exist when developer tools are installed. Checked before `xcrun` is ever called, because on a
    /// Mac without developer tools `xcrun` offers to install them.
    static let developerFolders = [
        "/Library/Developer/CommandLineTools",
        "/Applications/Xcode.app/Contents/Developer",
    ]

    public init(home: String = NSHomeDirectory(), runner: any ToolRunning = SystemToolRunner(),
                exists: @escaping @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
                linkTarget: @escaping @Sendable (String) -> String? = {
                    try? FileManager.default.destinationOfSymbolicLink(atPath: $0)
                }) {
        self.home = home
        self.runner = runner
        self.exists = exists
        self.linkTarget = linkTarget
    }

    /// The folder where simulator devices keep their data.
    public var devicesFolder: String { home + "/Library/Developer/CoreSimulator/Devices" }

    /// Whether developer tools are installed and `simctl` can be run. Runs `xcrun --find simctl` only when a
    /// developer folder exists and the selected developer folder (if the select link is there) exists too.
    public func isAvailable() -> Bool {
        guard exists(Self.xcrunPath), Self.developerFolders.contains(where: exists), selectedFolderExists() else {
            return false
        }
        return runner.run(Self.xcrunPath, ["--find", "simctl"], timeout: 15)?.status == 0
    }

    /// False when `/var/db/xcode_select_link` exists but points at a folder that is gone (a removed Xcode). Without
    /// the link there is nothing to check.
    func selectedFolderExists() -> Bool {
        guard let target = linkTarget(Self.selectLinkPath) else { return true }
        let absolute = target.hasPrefix("/") ? target : "/var/db/" + target
        return exists(absolute)
    }

    /// Simulators Xcode reports as unavailable, largest first.
    public func unavailableDevices() -> ToolQuery<[SimulatorDevice]> {
        guard isAvailable() else { return .notInstalled }
        guard let output = runner.run(Self.xcrunPath, ["simctl", "list", "devices", "unavailable", "-j"], timeout: 60),
              output.status == 0,
              let root = Self.jsonObject(output.stdout),
              let groups = root["devices"] as? [String: Any] else { return .failed }
        var devices: [SimulatorDevice] = []
        for (runtime, value) in groups {
            for case let entry as [String: Any] in (value as? [Any] ?? []) {
                guard let udid = entry["udid"] as? String, !udid.isEmpty else { continue }
                let path = devicesFolder + "/" + udid
                devices.append(SimulatorDevice(name: entry["name"] as? String ?? udid, udid: udid,
                                               runtimeIdentifier: runtime, dataPath: path,
                                               bytes: DiskUsage.allocatedSize(atPath: path)))
            }
        }
        return .ready(devices.sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.name < $1.name })
    }

    /// Removes one simulator with `xcrun simctl delete <udid>`, which also tells CoreSimulator it is gone.
    public func delete(udid: String) -> ToolActionOutcome {
        guard UUID(uuidString: udid) != nil else { return .failed }
        return perform(["simctl", "delete", udid], timeout: 120)
    }

    /// Removes every unavailable simulator with `xcrun simctl delete unavailable`.
    public func deleteUnavailable() -> ToolActionOutcome {
        perform(["simctl", "delete", "unavailable"], timeout: 600)
    }

    /// Simulator runtimes, newest platform versions first. Marks a runtime `isOld` when no device uses it and a newer
    /// runtime for the same platform exists. If the device list cannot be read, no runtime is marked old.
    /// On Xcode versions without `simctl runtime`, the list is empty rather than an error.
    public func runtimes() -> ToolQuery<[SimulatorRuntime]> {
        guard isAvailable() else { return .notInstalled }
        guard let output = runner.run(Self.xcrunPath, ["simctl", "runtime", "list", "-j"], timeout: 60),
              output.status == 0 else { return .ready([]) }
        guard let root = Self.jsonObject(output.stdout) else { return .ready([]) }

        // Runtimes that a device uses. If the device list is unreadable, treat every runtime as in use.
        let inUse: Set<String>? = devicesByRuntime()
        var parsed: [(identifier: String, runtime: String, platform: String, version: String, build: String?,
                      bytes: Int64, state: String?, deletable: Bool)] = []
        for case let entry as [String: Any] in root.values {
            guard let identifier = entry["identifier"] as? String, !identifier.isEmpty else { continue }
            let platform = entry["platformIdentifier"] as? String ?? ""
            // Devices name their runtime by runtimeIdentifier ("com.apple.CoreSimulator.SimRuntime.iOS-26-5"), while
            // `identifier` is the disk image's UUID that `simctl runtime delete` takes.
            let runtime = entry["runtimeIdentifier"] as? String ?? identifier
            parsed.append((identifier, runtime, platform, entry["version"] as? String ?? "", entry["build"] as? String,
                           Self.int64(entry["sizeBytes"]), entry["state"] as? String,
                           entry["deletable"] as? Bool ?? false))
        }

        // The newest version per platform.
        var newest: [String: String] = [:]
        for item in parsed {
            if let current = newest[item.platform] {
                if VersionCompare.compare(item.version, current) == .orderedDescending { newest[item.platform] = item.version }
            } else {
                newest[item.platform] = item.version
            }
        }

        let runtimes = parsed.map { item -> SimulatorRuntime in
            let used = inUse.map { $0.contains(item.runtime) } ?? true
            let older = newest[item.platform].map { VersionCompare.compare(item.version, $0) == .orderedAscending } ?? false
            return SimulatorRuntime(identifier: item.identifier, name: Self.displayName(platform: item.platform,
                                                                                    version: item.version,
                                                                                    identifier: item.identifier),
                                    version: item.version, build: item.build, platformIdentifier: item.platform,
                                    bytes: item.bytes, state: item.state, isDeletable: item.deletable,
                                    isInUse: used, isOld: !used && older)
        }
        return .ready(runtimes.sorted { a, b in
            if a.platformIdentifier != b.platformIdentifier { return (a.platformIdentifier ?? "") < (b.platformIdentifier ?? "") }
            return VersionCompare.compare(a.version, b.version) == .orderedDescending
        })
    }

    /// Removes one runtime with `xcrun simctl runtime delete <identifier>`. Pass only identifiers from `runtimes()`
    /// that the UI has confirmed.
    public func deleteRuntime(_ identifier: String) -> ToolActionOutcome {
        perform(["simctl", "runtime", "delete", identifier], timeout: 600)
    }

    // MARK: - Helpers

    private func perform(_ arguments: [String], timeout: TimeInterval) -> ToolActionOutcome {
        guard isAvailable() else { return .notInstalled }
        guard let output = runner.run(Self.xcrunPath, arguments, timeout: timeout), output.status == 0 else { return .failed }
        return .succeeded
    }

    /// Runtime identifiers that at least one device has booted on, or nil when the device list cannot be read.
    /// Xcode makes a device for every runtime, and those that were never booted do not use the runtime.
    private func devicesByRuntime() -> Set<String>? {
        guard let output = runner.run(Self.xcrunPath, ["simctl", "list", "devices", "-j"], timeout: 60),
              output.status == 0, let root = Self.jsonObject(output.stdout),
              let groups = root["devices"] as? [String: Any] else { return nil }
        var used = Set<String>()
        for (runtime, value) in groups {
            let devices = (value as? [Any]) ?? []
            let booted = devices.contains { device in
                guard let entry = device as? [String: Any] else { return false }
                let bootedBefore = !((entry["lastBootedAt"] as? String) ?? "").isEmpty
                return bootedBefore || (entry["state"] as? String) == "Booted"
            }
            if booted { used.insert(runtime) }
        }
        return used
    }

    static func jsonObject(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func int64(_ value: Any?) -> Int64 {
        if let number = value as? NSNumber { return number.int64Value }
        if let text = value as? String { return Int64(text) ?? 0 }
        return 0
    }

    /// "iOS 17.5" for `com.apple.platform.iphonesimulator`; falls back to the identifier's last part.
    static func displayName(platform: String, version: String, identifier: String) -> String {
        let names = [
            "com.apple.platform.iphonesimulator": "iOS",
            "com.apple.platform.appletvsimulator": "tvOS",
            "com.apple.platform.watchsimulator": "watchOS",
            "com.apple.platform.xrsimulator": "visionOS",
        ]
        let platformName = names[platform] ?? identifier.components(separatedBy: ".").last ?? identifier
        return version.isEmpty ? platformName : "\(platformName) \(version)"
    }
}
