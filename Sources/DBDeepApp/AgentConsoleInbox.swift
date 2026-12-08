import Foundation

struct AgentConsoleInbox {
    struct Request: Codable {
        let id: UUID
        let connectionID: UUID?
        let query: String
    }

    private let directory: URL
    let workspace: URL
    static let changed = Notification.Name("studio.dbdbdeep.agent.console-append")

    init(workspace: URL) {
        self.workspace = workspace
        directory = workspace.appendingPathComponent("AgentConsoleInbox", isDirectory: true)
    }

    func enqueue(_ query: String, connectionID: UUID?) throws -> Request {
        let request = Request(id: UUID(), connectionID: connectionID, query: query)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let timestamp = Int64(Date().timeIntervalSince1970 * 1_000_000)
        let name = "\(timestamp)-\(request.id.uuidString).json"
        try JSONEncoder().encode(request).write(to: directory.appendingPathComponent(name), options: .atomic)
        DistributedNotificationCenter.default().postNotificationName(
            Self.changed, object: workspace.standardizedFileURL.path, userInfo: nil, deliverImmediately: true
        )
        return request
    }

    func pendingFiles() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func read(_ file: URL) throws -> Request {
        try JSONDecoder().decode(Request.self, from: Data(contentsOf: file))
    }

    func complete(_ file: URL) throws {
        try FileManager.default.removeItem(at: file)
    }
}
