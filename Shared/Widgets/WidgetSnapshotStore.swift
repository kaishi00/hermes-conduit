import Foundation

struct WidgetSnapshotStore {
    static let appGroup = "group.com.milim.relay.launcher"
    static let filename = "launcher-v1.json"
    private let directory: URL
    private let fileManager: FileManager
    private let writeObserver: (() -> Void)?

    init(directory: URL, fileManager: FileManager = .default, writeObserver: (() -> Void)? = nil) {
        self.directory = directory
        self.fileManager = fileManager
        self.writeObserver = writeObserver
    }

    static var production: WidgetSnapshotStore? {
        guard let directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) else { return nil }
        return WidgetSnapshotStore(directory: directory)
    }

    func read() -> WidgetSnapshot? {
        let url = directory.appendingPathComponent(Self.filename)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        var snapshot: WidgetSnapshot?
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(
            readingItemAt: url, options: [], error: &coordinationError
        ) { coordinatedURL in
            guard let data = try? Data(contentsOf: coordinatedURL),
                  let value = try? JSONDecoder().decode(WidgetSnapshot.self, from: data),
                  value.schemaVersion == WidgetSnapshot.currentSchemaVersion else { return }
            snapshot = value
        }
        return snapshot
    }

    @discardableResult
    func write(_ snapshot: WidgetSnapshot) throws -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(snapshot)
        let url = directory.appendingPathComponent(Self.filename)
        if !fileManager.fileExists(atPath: directory.path) {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [
                .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication,
            ])
        }
        var wrote = false
        var writeError: Error?
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: url, options: .forReplacing, error: &coordinationError
        ) { coordinatedURL in
            if let previous = try? Data(contentsOf: coordinatedURL), previous == data {
                return
            }
            do {
                try data.write(to: coordinatedURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                wrote = true
            } catch {
                writeError = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let writeError { throw writeError }
        if wrote { writeObserver?() }
        return wrote
    }
}
