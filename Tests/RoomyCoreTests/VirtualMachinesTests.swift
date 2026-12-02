import Foundation
import XCTest
@testable import RoomyCore

/// Virtual machine images: each app's folder, names without extensions, allocated sizes (sparse disks count only
/// what they use), last-used dates, and Docker's disk, which is never offered for the Trash.
final class VirtualMachinesTests: XCTestCase {
    private var home = ""
    private let fm = FileManager.default
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        let base = fm.temporaryDirectory.appendingPathComponent("RoomyVMs-\(UUID().uuidString)")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        home = DiskScanner.standardize(base.path)
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(atPath: home)
    }

    @discardableResult
    private func file(_ relative: String, bytes: Int = 20_000) throws -> String {
        let path = home + "/" + relative
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: 3, count: bytes).write(to: URL(fileURLWithPath: path))
        return path
    }

    /// Sets the modification date of a folder and everything inside it.
    private func age(_ relative: String, days: Double) throws {
        let date = now.addingTimeInterval(-days * 86_400)
        let root = home + "/" + relative
        var paths = [root]
        if let walker = fm.enumerator(atPath: root) {
            while let sub = walker.nextObject() as? String { paths.append(root + "/" + sub) }
        }
        for path in paths {
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: path)
        }
    }

    /// A finder that runs no real `ps`: no process is running unless a test gives its command lines.
    private func finder(processes: String? = nil) -> VirtualMachineFinder {
        let runner = FakeToolRunner(replies: processes.map { ["ps -axo args=": FakeToolRunner.reply($0)] } ?? [:])
        return VirtualMachineFinder(homePath: home, runner: runner)
    }

    func testFindsEachApp() throws {
        try file("Library/Containers/com.utmapp.UTM/Data/Documents/Windows 11.utm/config.plist")
        try file("Parallels/Mac.pvm/disk.hdd")
        try file("Documents/Parallels/Old.pvm/disk.hdd")
        try file("Virtual Machines.localized/Linux.vmwarevm/disk.vmdk")
        try file("Documents/Virtual Machines.localized/Ubuntu.vmwarevm/disk.vmdk")
        try file("VirtualBox VMs/Test Box/box.vdi")
        try file(".android/avd/Pixel_8.avd/config.ini")
        try file("Parallels/notes.txt")
        try file("VirtualBox VMs/.hidden/box.vdi")

        let found = finder().find()

        let pairs = Set(found.map { "\($0.app.rawValue):\($0.name)" })
        XCTAssertEqual(pairs, [
            "utm:Windows 11",
            "parallels:Mac",
            "parallels:Old",
            "vmware:Linux",
            "vmware:Ubuntu",
            "virtualBox:Test Box",
            "androidEmulator:Pixel_8",
        ])
        XCTAssertEqual(found.count, 7, "Plain files and hidden folders are not images")
        for image in found {
            XCTAssertTrue(image.canTrash, image.path)
            XCTAssertNil(image.note, image.path)
        }
    }

    func testBytesAreAllocatedSizes() throws {
        let path = try file("Parallels/Mac.pvm/disk.hdd", bytes: 200_000)
        let image = try XCTUnwrap(finder().find().first)

        XCTAssertEqual(image.path, home + "/Parallels/Mac.pvm")
        XCTAssertEqual(image.bytes, DiskUsage.allocatedSize(atPath: home + "/Parallels/Mac.pvm"))
        XCTAssertGreaterThanOrEqual(image.bytes, 200_000 - 4_096)
        XCTAssertTrue(fm.fileExists(atPath: path))
    }

    func testSparseDockerDiskCountsOnlyWhatIsUsed() throws {
        let path = home + "/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw"
        try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        _ = fm.createFile(atPath: path, contents: Data(repeating: 1, count: 4_096))
        let handle = try FileHandle(forUpdating: URL(fileURLWithPath: path))
        try handle.truncate(atOffset: 1_000_000_000)
        try handle.close()

        let docker = try XCTUnwrap(finder().find().first { $0.app == .docker })

        XCTAssertEqual(docker.path, path)
        XCTAssertEqual(docker.name, "Docker")
        XCTAssertFalse(docker.canTrash, "Docker manages its own disk, so it is never offered for the Trash")
        XCTAssertNotNil(docker.note)
        XCTAssertLessThan(docker.bytes, 100_000_000, "A sparse disk takes only the blocks it really uses")
    }

    func testNoDockerItemWithoutItsDisk() throws {
        try file("Parallels/Mac.pvm/disk.hdd")
        XCTAssertFalse(finder().find().contains { $0.app == .docker })
    }

    func testLastUsedIsTheNewestModificationInside() throws {
        try file("Parallels/Mac.pvm/disk.hdd")
        try age("Parallels/Mac.pvm", days: 400)
        let recent = now.addingTimeInterval(-5 * 86_400)
        try fm.setAttributes([.modificationDate: recent], ofItemAtPath: home + "/Parallels/Mac.pvm/disk.hdd")

        let image = try XCTUnwrap(finder().find().first)

        let lastUsed = try XCTUnwrap(image.lastUsed)
        XCTAssertEqual(lastUsed.timeIntervalSince1970, recent.timeIntervalSince1970, accuracy: 2)
    }

    func testImagesAreSortedBiggestFirst() throws {
        try file("Library/Containers/com.utmapp.UTM/Data/Documents/Small.utm/a", bytes: 20_000)
        try file("Library/Containers/com.utmapp.UTM/Data/Documents/Large.utm/a", bytes: 400_000)

        XCTAssertEqual(finder().find().map(\.name), ["Large", "Small"])
    }

    func testEmptyHomeFindsNothing() {
        XCTAssertTrue(finder().find().isEmpty)
    }

    /// A running Parallels machine keeps a memory file in its bundle, so it cannot be chosen.
    func testRunningParallelsMachineCannotBeTrashed() throws {
        try file("Parallels/Run.pvm/disk.hdd")
        try file("Parallels/Run.pvm/Run.mem")
        try file("Parallels/Off.pvm/disk.hdd")

        let found = finder().find()
        let running = try XCTUnwrap(found.first { $0.name == "Run" })
        XCTAssertFalse(running.canTrash)
        XCTAssertNotNil(running.note)
        XCTAssertTrue(try XCTUnwrap(found.first { $0.name == "Off" }).canTrash)
    }

    /// VMware keeps `.lck` folders inside a running machine's bundle.
    func testVMwareLockFolderMeansInUse() throws {
        try file("Virtual Machines/Busy.vmwarevm/disk.vmdk")
        try file("Virtual Machines/Busy.vmwarevm/Busy.lck/vmx.lck")
        let found = finder().find()
        XCTAssertFalse(try XCTUnwrap(found.first).canTrash)
    }

    /// The Android emulator keeps `.lock` files inside a running emulator's folder.
    func testAndroidLockFileMeansInUse() throws {
        try file(".android/avd/Busy.avd/config.ini")
        try file(".android/avd/Busy.avd/multiinstance.lock", bytes: 1)
        let found = finder().find()
        XCTAssertFalse(try XCTUnwrap(found.first).canTrash)
    }

    /// A machine whose program is running with its path on the command line is in use, and others are not.
    func testRunningProgramWithItsPathMeansInUse() throws {
        let utm = home + "/Library/Containers/com.utmapp.UTM/Data/Documents/Windows 11.utm"
        try file("Library/Containers/com.utmapp.UTM/Data/Documents/Windows 11.utm/config.plist")
        try file("Parallels/Mac.pvm/disk.hdd")
        let processes = """
            /Applications/UTM.app/Contents/XPCServices/QEMULauncher.xpc/QEMULauncher -f \(utm)/config.plist
            /usr/bin/grep Parallels/Mac.pvm
            """
        let found = finder(processes: processes).find()
        XCTAssertFalse(try XCTUnwrap(found.first { $0.name == "Windows 11" }).canTrash)
        XCTAssertTrue(try XCTUnwrap(found.first { $0.name == "Mac" }).canTrash, "a grep of the path is not the machine running")
    }

    /// The Android emulator's `.ini` file next to its `.avd` folder goes to the Trash with it.
    func testAndroidIniIsACompanionOfItsAvd() throws {
        try file(".android/avd/Pixel.avd/config.ini")
        try file(".android/avd/Pixel.ini", bytes: 100)
        let found = finder().find()
        let pixel = try XCTUnwrap(found.first)
        XCTAssertEqual(pixel.companionPaths, [home + "/.android/avd/Pixel.ini"])
        XCTAssertTrue(pixel.canTrash)
    }
}
