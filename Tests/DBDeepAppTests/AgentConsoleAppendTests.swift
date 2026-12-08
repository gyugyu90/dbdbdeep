import AppKit
import DBDeepCore
import XCTest
@testable import DBDeepApp

@MainActor
final class AgentConsoleAppendTests: XCTestCase {
    func testAppendsToLiveAndInactiveDraftsWithoutConnecting() throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = AppStore(directory: fixture.directory, readPassword: { _ in
            XCTFail("Appending must not read credentials")
            return ""
        })
        let liveDraft = "SELECT 'typing 한글 🌷' FROM dual -- leave this comment"
        store.query = liveDraft
        store.cursorLocation = 8
        _ = try AgentCLI.enqueueConsoleQuery("UPDATE items SET value = 4;\n", on: fixture.oracle.id.uuidString, directory: fixture.directory)
        _ = try AgentCLI.enqueueConsoleQuery("db.items.find({active: true})", on: fixture.mongo.id.uuidString, directory: fixture.directory)
        XCTAssertEqual(store.query, liveDraft)

        store.importAgentConsoleQueries()
        XCTAssertEqual(store.query, liveDraft + "\n;\n\nUPDATE items SET value = 4;\n")
        XCTAssertEqual(store.cursorLocation, 8)
        XCTAssertEqual(store.selectedID, fixture.oracle.id)
        XCTAssertTrue(store.connectedIDs.isEmpty)
        XCTAssertTrue(store.history.isEmpty)

        let reopened = AppStore(directory: fixture.directory)
        XCTAssertEqual(reopened.query, store.query)
        reopened.select(fixture.mongo)
        XCTAssertEqual(reopened.query, WorkspaceDefaults.query(for: .mongodb) + "\n\ndb.items.find({active: true})")
    }

    func testIncompleteDraftLeavesRequestsInOrderUntilItCanAppend() throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = AppStore(directory: fixture.directory)
        let inbox = AgentConsoleInbox(workspace: fixture.directory)
        let id = fixture.oracle.id.uuidString
        store.query = "SELECT 'unfinished"
        _ = try AgentCLI.enqueueConsoleQuery("SELECT 1 FROM dual;", on: id, directory: fixture.directory)
        _ = try AgentCLI.enqueueConsoleQuery("SELECT 2 FROM dual;", on: id, directory: fixture.directory)
        store.importAgentConsoleQueries()
        XCTAssertEqual(store.query, "SELECT 'unfinished")
        XCTAssertEqual(try inbox.pendingFiles().count, 2)

        store.query = "SELECT 'finished' FROM dual;"
        store.importAgentConsoleQueries()
        XCTAssertEqual(store.query, "SELECT 'finished' FROM dual;\n\nSELECT 1 FROM dual;\n\nSELECT 2 FROM dual;")
        XCTAssertTrue(try inbox.pendingFiles().isEmpty)
    }

    func testAlreadySavedRequestDoesNotAppendAgainAfterReopening() throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let inbox = AgentConsoleInbox(workspace: fixture.directory)
        let command = "SELECT 7 FROM dual;"
        _ = try AgentCLI.enqueueConsoleQuery(command, on: fixture.oracle.id.uuidString, directory: fixture.directory)
        let file = try XCTUnwrap(inbox.pendingFiles().first)
        let request = try Data(contentsOf: file)
        let store = AppStore(directory: fixture.directory)
        store.importAgentConsoleQueries()
        store.query += "\n-- more edits"
        store.persist(waitForDrafts: true)
        try request.write(to: file, options: .atomic)
        let reopened = AppStore(directory: fixture.directory)
        reopened.importAgentConsoleQueries()
        XCTAssertEqual(reopened.query, store.query)
        XCTAssertTrue(try inbox.pendingFiles().isEmpty)
    }

    func testOnlyQueuesOneStatementForAnEnabledRemoteConnection() throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let disabled = DBConnection(name: "Disabled", kind: .oracle)
        try WorkspaceFileStore(directory: fixture.directory).save(.init(connections: [fixture.oracle, disabled], bookmarks: []))
        XCTAssertThrowsError(try AgentCLI.enqueueConsoleQuery("SELECT 1 FROM dual;", on: disabled.id.uuidString, directory: fixture.directory))
        XCTAssertThrowsError(try AgentCLI.enqueueConsoleQuery("SELECT 1; SELECT 2;", on: fixture.oracle.id.uuidString, directory: fixture.directory))
        XCTAssertTrue(try AgentConsoleInbox(workspace: fixture.directory).pendingFiles().isEmpty)
    }

    func testEditorAppendPreservesSelectionAndCanBeUndone() throws {
        let fixture = try fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = AppStore(directory: fixture.directory)
        store.query = "SELECT 1;"
        let editor = SQLTextEditor(text: .constant(store.query), selection: .constant(""), completionContextID: store.selectedID,
                                   agentConsoleAppends: store.agentConsoleAppends.eraseToAnyPublisher())
        let coordinator = editor.makeCoordinator()
        let scroll = editor.makeScrollView(coordinator: coordinator)
        defer { coordinator.stopObserving() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 280), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = scroll
        let view = try XCTUnwrap(scroll.documentView as? NSTextView)
        window.makeFirstResponder(view)
        let selection = NSRange(location: 3, length: 2)
        view.setSelectedRange(selection)
        _ = try AgentCLI.enqueueConsoleQuery("SELECT 2;", on: fixture.oracle.id.uuidString, directory: fixture.directory)
        store.importAgentConsoleQueries()
        XCTAssertEqual(view.selectedRange(), selection)
        XCTAssertEqual(view.string, "SELECT 1;\n\nSELECT 2;")
        view.undoManager?.undo()
        XCTAssertEqual(view.string, "SELECT 1;")
    }

    func testStartingThePlaygroundImportsAQueuedQueryWithoutRunningIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try AgentCLI.enqueueConsoleQuery("SELECT count(*) FROM customers;", on: "demo", directory: directory)
        let store = AppStore(directory: directory)
        XCTAssertEqual(store.query, WorkspaceDefaults.sampleQuery)
        await store.start()
        XCTAssertEqual(store.query, WorkspaceDefaults.sampleQuery + "\n\nSELECT count(*) FROM customers;")
        XCTAssertTrue(store.history.isEmpty)
        XCTAssertNil(store.result)
    }

    private func fixture() throws -> (directory: URL, oracle: DBConnection, mongo: DBConnection) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var oracle = DBConnection(name: "Oracle fixture", kind: .oracle)
        var mongo = DBConnection(name: "Mongo fixture", kind: .mongodb)
        oracle.allowsAgentQueries = true
        mongo.allowsAgentQueries = true
        try WorkspaceFileStore(directory: directory).save(.init(
            connections: [oracle, mongo], bookmarks: [],
            drafts: [oracle.id.uuidString: "SELECT 'on disk' FROM dual;"], selectedConnection: oracle.id
        ))
        return (directory, oracle, mongo)
    }
}
