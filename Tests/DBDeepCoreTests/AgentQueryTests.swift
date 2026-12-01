import XCTest
import DBDeepCore

final class AgentQueryTests: XCTestCase {
    func testAgentWritesRequireOneRecordChange() {
        XCTAssertNotNil(SQLStatementLocator.writeStatement(in: "-- approved fixture\nUPDATE items SET flag = 1 WHERE id = 7;"))
        XCTAssertNil(SQLStatementLocator.writeStatement(in: "UPDATE items SET flag = 1; DROP TABLE items;"))
        XCTAssertNil(SQLStatementLocator.writeStatement(in: "CREATE TABLE items (id INT);"))
        XCTAssertNil(SQLStatementLocator.writeStatement(in: "SELECT id FROM items"))

        XCTAssertNotNil(MongoQueryDocument.writeStatement(in: #"{"delete":"items","deletes":[{"q":{"id":7},"limit":1}]}"#))
        XCTAssertNil(MongoQueryDocument.writeStatement(in: #"{"drop":"items"}"#))
        XCTAssertNil(MongoQueryDocument.writeStatement(in: #"{"delete":"items","deletes":[]}"#))
        XCTAssertNil(MongoQueryDocument.writeStatement(in: #"{"delete":"items","deletes":[{"q":{"id":7},"limit":1}],"writeConcern":{"w":0}}"#))
        XCTAssertNil(MongoQueryDocument.writeStatement(in: #"{"ordered":true,"insert":"items","documents":[{"id":7}]}"#))
    }

    func testAgentSQLiteQueriesAreBoundedAndCannotWrite() async throws {
        let database = try SQLiteDatabase(path: ":memory:")
        _ = try await database.execute("CREATE TABLE items (name TEXT); INSERT INTO items VALUES ('first')")

        for sql in ["INSERT INTO items VALUES ('added')", "SELECT name FROM items; DELETE FROM items", "PRAGMA user_version = 2"] {
            do {
                _ = try await database.executeAgentQuery(sql)
                XCTFail("Non-SELECT statement accepted")
            } catch is DatabaseError {}
        }
        let selected = try await database.executeAgentQuery("SELECT name FROM items")
        XCTAssertEqual(selected.rows, [["first"]])
        let bounded = try await database.executeAgentQuery("""
            WITH RECURSIVE seq(n) AS (VALUES(1) UNION ALL SELECT n + 1 FROM seq WHERE n < 120)
            SELECT n FROM seq
            """)
        XCTAssertEqual(bounded.rows.count, 100)
        XCTAssertTrue(bounded.truncated)
        let ordinaryWrite = try await database.execute("DELETE FROM items")
        XCTAssertEqual(ordinaryWrite.affected, 1)
    }

    func testExistingConnectionsDefaultToAgentAccessDisabled() throws {
        let connection = DBConnection(name: "Fixture")
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(connection)) as? [String: Any])
        fields.removeValue(forKey: "allowsAgentQueries")
        let existing = try JSONDecoder().decode(DBConnection.self, from: JSONSerialization.data(withJSONObject: fields))
        XCTAssertFalse(existing.allowsAgentQueries)
        var enabled = existing
        enabled.allowsAgentQueries = true
        XCTAssertTrue(try JSONDecoder().decode(DBConnection.self, from: JSONEncoder().encode(enabled)).allowsAgentQueries)
    }
}
