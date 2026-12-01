import DBDeepCore
import XCTest
@testable import DBDeepApp

final class AgentWriteApprovalTests: XCTestCase {
    @MainActor
    func testCancelledWriteStopsBeforeReadingCredentials() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let sql = "DELETE FROM items WHERE id = 7;"
        var calls = 0
        do {
            _ = try await AgentCLI.executeWrite(sql, on: fixture.target.id.uuidString, directory: fixture.directory) { command, target in
                calls += 1
                XCTAssertEqual(command, sql)
                XCTAssertEqual(target, fixture.target)
                return false
            }
            XCTFail("A cancelled write cannot proceed")
        } catch let error as DatabaseError {
            XCTAssertEqual(error.message, "Write cancelled before execution.")
        }
        XCTAssertEqual(calls, 1)
    }

    @MainActor
    func testApprovalDoesNotApplyToChangedConnection() async throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        do {
            _ = try await AgentCLI.executeWrite("INSERT INTO items VALUES (7);", on: fixture.target.id.uuidString, directory: fixture.directory) { _, target in
                var changed = target
                changed.host = "changed.example.invalid"
                do {
                    try fixture.store.save(.init(connections: [changed], bookmarks: []))
                    return true
                } catch {
                    XCTFail("Could not update the test connection: \(error)")
                    return false
                }
            }
            XCTFail("Approval for the original connection must not apply after a change")
        } catch let error as DatabaseError {
            XCTAssertTrue(error.message.contains("connection changed"))
        }
    }

    private func fixture() throws -> (directory: URL, store: WorkspaceFileStore, target: DBConnection) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = WorkspaceFileStore(directory: directory)
        var connection = DBConnection(name: "Fixture", kind: .oracle, host: "fixture.example.invalid")
        connection.allowsAgentQueries = true
        try store.save(.init(connections: [connection], bookmarks: []))
        return (directory, store, connection)
    }
}
