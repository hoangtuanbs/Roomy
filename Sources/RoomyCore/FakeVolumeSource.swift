import Foundation

/// A volume source with made-up drives, for the flow test and the unit tests. A path in `unresponsive` stalls for
/// `stallSeconds` when its properties are read, as a network share that is offline does.
public struct FakeVolumeSource: VolumeSource {
    public var records: [MountRecord]
    public var properties: [String: VolumeProperties]
    public var unresponsive: Set<String>
    public var stallSeconds: TimeInterval

    public init(
        records: [MountRecord],
        properties: [String: VolumeProperties] = [:],
        unresponsive: Set<String> = [],
        stallSeconds: TimeInterval = 5
    ) {
        self.records = records
        self.properties = properties
        self.unresponsive = unresponsive
        self.stallSeconds = stallSeconds
    }

    public func mounts() -> [MountRecord] { records }

    public func properties(ofVolumeAt path: String) -> VolumeProperties? {
        if unresponsive.contains(path) { Thread.sleep(forTimeInterval: stallSeconds) }
        return properties[path]
    }
}
