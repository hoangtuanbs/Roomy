import Foundation

/// The apps whose virtual machine images the finder knows about.
public enum VirtualMachineApp: String, CaseIterable, Sendable {
    case utm, parallels, vmware, virtualBox, androidEmulator, docker

    /// The app's name as its users know it. Product names are not translated.
    public var label: String {
        switch self {
        case .utm: return "UTM"
        case .parallels: return "Parallels Desktop"
        case .vmware: return "VMware Fusion"
        case .virtualBox: return "VirtualBox"
        case .androidEmulator: return "Android Emulator"
        case .docker: return "Docker Desktop"
        }
    }
}

/// One virtual machine image, or Docker's disk, with what it takes on disk.
public struct VirtualMachine: Sendable, Identifiable, Hashable {
    public var id: String { path }
    public let path: String
    /// The name without its bundle extension, such as "Windows 11" for `Windows 11.utm`.
    public let name: String
    public let app: VirtualMachineApp
    /// The space the image takes on disk. Sparse disks count only what they really use.
    public let bytes: Int64
    /// The newest modification date inside the image, which is when it was last run or changed. Nil when unknown.
    public let lastUsed: Date?
    /// False when RoomyDisk must not move the item to the Trash (Docker's disk, which Docker manages itself).
    public let canTrash: Bool
    /// A short note to show with the item, such as why it cannot be trashed. Nil when there is nothing to say.
    public let note: String?

    public init(path: String, name: String, app: VirtualMachineApp, bytes: Int64, lastUsed: Date?,
                canTrash: Bool, note: String? = nil) {
        self.path = path
        self.name = name
        self.app = app
        self.bytes = bytes
        self.lastUsed = lastUsed
        self.canTrash = canTrash
        self.note = note
    }
}

/// Finds virtual machine images from UTM, Parallels, VMware Fusion, VirtualBox, the Android emulator and Docker
/// Desktop. It only looks. Virtual machines are never preselected for removal: the user always chooses them.
public struct VirtualMachineFinder: Sendable {
    public let homePath: String
    /// The most files read inside one image to find its last-used date. Past this, the newest date seen is used.
    public var maxEntriesPerImage = 20_000
    let policy: SafetyPolicy

    /// Where an app keeps its images: a folder, and the bundle extension its images end with (nil for any folder).
    struct Location: Sendable {
        let app: VirtualMachineApp
        let folder: String
        let extensionName: String?
    }

    public init(homePath: String = NSHomeDirectory()) {
        self.homePath = DiskScanner.standardize(homePath)
        self.policy = SafetyPolicy(homePath: homePath)
    }

    /// The images found, largest first. Blocking: call it off the main thread.
    public func find() -> [VirtualMachine] {
        var found: [VirtualMachine] = []
        var seen = Set<String>()
        for location in locations() {
            for entry in DirectoryReader.list(path: location.folder) ?? [] {
                guard entry.kind == .directory, !entry.name.hasPrefix(".") else { continue }
                let path = DiskScanner.join(location.folder, entry.name)
                guard seen.insert(path).inserted else { continue }
                if let image = image(atPath: path, entryName: entry.name, location: location) {
                    found.append(image)
                }
            }
        }
        if let docker = dockerDisk() {
            found.append(docker)
        }
        return found.sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.path < $1.path }
    }

    /// The folders each app keeps its images in, under home.
    func locations() -> [Location] {
        let home = homePath
        return [
            Location(app: .utm, folder: home + "/Library/Containers/com.utmapp.UTM/Data/Documents", extensionName: "utm"),
            Location(app: .parallels, folder: home + "/Parallels", extensionName: "pvm"),
            Location(app: .parallels, folder: home + "/Documents/Parallels", extensionName: "pvm"),
            Location(app: .vmware, folder: home + "/Virtual Machines.localized", extensionName: "vmwarevm"),
            Location(app: .vmware, folder: home + "/Virtual Machines", extensionName: "vmwarevm"),
            Location(app: .vmware, folder: home + "/Documents/Virtual Machines.localized", extensionName: "vmwarevm"),
            Location(app: .virtualBox, folder: home + "/VirtualBox VMs", extensionName: nil),
            Location(app: .androidEmulator, folder: home + "/.android/avd", extensionName: "avd"),
        ]
    }

    /// The path of Docker Desktop's disk image, which Docker manages itself.
    func dockerDiskPath() -> String {
        homePath + "/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw"
    }

    private func image(atPath path: String, entryName: String, location: Location) -> VirtualMachine? {
        let name: String
        if let ext = location.extensionName {
            guard (entryName as NSString).pathExtension.lowercased() == ext else { return nil }
            name = (entryName as NSString).deletingPathExtension
        } else {
            name = entryName
        }
        guard !policy.verdict(for: path).isBlocked else { return nil }
        let bytes = DiskUsage.allocatedSize(atPath: path)
        return VirtualMachine(path: path, name: name, app: location.app, bytes: bytes,
                              lastUsed: lastUsed(atPath: path), canTrash: true)
    }

    private func dockerDisk() -> VirtualMachine? {
        let path = dockerDiskPath()
        guard let entry = DirectoryReader.entry(atPath: path), entry.kind == .file else { return nil }
        return VirtualMachine(
            path: path,
            name: "Docker",
            app: .docker,
            bytes: DiskUsage.allocatedSize(atPath: path),
            lastUsed: lastUsed(atPath: path),
            canTrash: false,
            note: String(localized: "Docker Desktop keeps its disk here. Shrink or reset it in Docker Desktop instead of removing it here.")
        )
    }

    /// The newest modification date of the image and what is inside it, reading at most `maxEntriesPerImage` entries.
    func lastUsed(atPath path: String) -> Date? {
        guard let root = DirectoryReader.entry(atPath: path) else { return nil }
        var newest = root.modified
        var stack = [path]
        var examined = 0
        search: while let folder = stack.popLast() {
            for entry in DirectoryReader.list(path: folder) ?? [] {
                if examined >= maxEntriesPerImage || Task.isCancelled { break search }
                examined += 1
                newest = max(newest, entry.modified)
                if entry.kind == .directory {
                    stack.append(DiskScanner.join(folder, entry.name))
                }
            }
        }
        return Date(timeIntervalSince1970: TimeInterval(newest))
    }
}
