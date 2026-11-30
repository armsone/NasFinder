#if !targetEnvironment(macCatalyst)
import Foundation

/// A failed cut stays inside the app, outside Documents, projects, and backups.
/// The raw recording is accessible only to the same trimmer on retry.
struct AiShotPendingTrim: Codable, Identifiable, Sendable {
    let id: UUID
    let trigger: Double
    let timing: AiShotDurationPreset
    let kind: AiShotTriggerKind
    let isPrivate: Bool
    var alreadyTrimmed: Bool? = nil

    static var root: URL { URL.applicationSupportDirectory.appendingPathComponent("AiShotPendingTrims", isDirectory: true) }
    var mediaName: String { "AiShot-" + id.uuidString + ".mov" }
    private func folder(in root: URL) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }

    static func retain(recording: URL, trigger: Double, timing: AiShotDurationPreset, kind: AiShotTriggerKind,
                       isPrivate: Bool, alreadyTrimmed: Bool = false, root: URL = root) throws -> Self {
        let files = FileManager.default
        let item = Self(id: UUID(), trigger: trigger, timing: timing, kind: kind, isPrivate: isPrivate,
                        alreadyTrimmed: alreadyTrimmed ? true : nil)
        var directory = root
        let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.complete]
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: protection)
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try directory.setResourceValues(attributes)
        let destination = item.folder(in: root)
        try files.createDirectory(at: destination, withIntermediateDirectories: false, attributes: protection)
        do {
            let manifest = destination.appendingPathComponent("trim.json")
            try JSONEncoder().encode(item).write(to: manifest, options: [.atomic, .completeFileProtection])
            try files.setAttributes(protection, ofItemAtPath: recording.path)
            try files.moveItem(at: recording, to: destination.appendingPathComponent("recording.mov"))
            return item
        } catch {
            try? files.removeItem(at: destination)
            throw error
        }
    }

    static func list(isPrivate: Bool, root: URL = root) -> [Self] {
        let files = FileManager.default
        let entries = (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return entries.compactMap { directory in
            guard let id = UUID(uuidString: directory.lastPathComponent),
                  let data = try? Data(contentsOf: directory.appendingPathComponent("trim.json")),
                  let item = try? JSONDecoder().decode(Self.self, from: data),
                  item.id == id, item.isPrivate == isPrivate,
                  files.fileExists(atPath: directory.appendingPathComponent("recording.mov").path) else { return nil }
            return item
        }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    func retry(root: URL = Self.root) async throws -> AiShotResult {
        let directory = folder(in: root)
        if alreadyTrimmed == true {
            let target = directory.appendingPathComponent(mediaName)
            if !FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.copyItem(at: directory.appendingPathComponent("recording.mov"), to: target)
            }
            return AiShotResult(kind: kind, url: target, triggerTime: trigger)
        }
        let cut = try await AiShotCameraController.trimCapture(at: directory.appendingPathComponent("recording.mov"),
                                                             triggerTime: trigger, timing: timing, kind: kind)
        defer { try? FileManager.default.removeItem(at: cut.url) }
        let target = directory.appendingPathComponent(mediaName)
        if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
        try FileManager.default.moveItem(at: cut.url, to: target)
        return AiShotResult(kind: kind, url: target, triggerTime: cut.triggerTime)
    }

    func discard(root: URL = Self.root) throws {
        try FileManager.default.removeItem(at: folder(in: root))
    }
}
#endif
