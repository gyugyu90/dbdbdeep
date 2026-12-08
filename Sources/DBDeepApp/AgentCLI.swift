import Foundation
import DBDeepCore

@MainActor
enum AgentCLI {
    private struct Connection: Encodable {
        let id: String
        let name: String
        let database: String
    }

    private struct Response<Value: Encodable>: Encodable {
        let version = 1
        let result: Value
    }

    private struct Failure: Encodable {
        let version = 1
        let error: String
    }

    private struct ConsoleAppend: Encodable {
        let requestID: UUID
        let queued = true
    }

    private static let maximumQueryBytes = 64 * 1024
    private static let maximumResponseBytes = 256 * 1024
    private static let usage = "dbdbdeep agent connections | agent schema <connection-id> | agent query <connection-id> | agent write <connection-id> | agent console append <connection-id> (query on stdin)"

    static func run(_ arguments: [String], directory: URL = WorkspaceDefaults.directory) async -> Int32 {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            switch arguments.first {
            case "help", "--help", nil:
                try write(Response(result: usage), encoder: encoder)
            case "connections" where arguments.count == 1:
                let profiles = try enabledConnections(in: directory)
                let connections = [Connection(id: "demo", name: "SQLite demo", database: "SQLite")] + profiles.map {
                    Connection(id: $0.id.uuidString, name: $0.name, database: $0.databaseName)
                }
                try write(Response(result: connections), encoder: encoder)
            case "schema", "query":
                guard arguments.count == 2 else { throw DatabaseError(usage) }
                let sql = arguments[0] == "query" ? try readQuery() : nil
                let result = try await query(sql, on: arguments[1], directory: directory)
                try writeResult(result, encoder: encoder)
            case "write":
                guard arguments.count == 2 else { throw DatabaseError(usage) }
                let result = try await executeWrite(
                    try readQuery(), on: arguments[1], directory: directory, confirm: AgentWriteApproval.confirm
                )
                try writeResult(result, encoder: encoder)
            case "console":
                guard arguments.count == 3, arguments[1] == "append" else { throw DatabaseError(usage) }
                let request = try enqueueConsoleQuery(try readQuery(), on: arguments[2], directory: directory)
                try write(Response(result: ConsoleAppend(requestID: request.id)), encoder: encoder)
            default:
                throw DatabaseError(usage)
            }
            return 0
        } catch {
            let message = (error as? DatabaseError)?.message ?? "The local dbdbdeep workspace could not be read."
            try? write(Failure(error: message), encoder: encoder)
            return 1
        }
    }

    static func enqueueConsoleQuery(_ query: String, on id: String, directory: URL) throws -> AgentConsoleInbox.Request {
        let target = id == "demo" ? nil : try connection(id, in: directory)
        if id == "demo", let workspace = try WorkspaceFileStore(directory: directory).load(),
           !workspace.connections.contains(where: { $0.kind == .sample }) {
            throw DatabaseError("The workspace has no SQLite playground console.")
        }
        guard QueryLanguage(target?.kind).singleStatement(in: query) != nil else {
            throw DatabaseError("Pass one complete query to append to the console.")
        }
        do {
            return try AgentConsoleInbox(workspace: directory).enqueue(query, connectionID: target?.id)
        } catch {
            throw DatabaseError("Could not queue the query for the local dbdbdeep console.")
        }
    }

    private static func enabledConnections(in directory: URL) throws -> [DBConnection] {
        let file = directory.appendingPathComponent("workspace.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        struct Profiles: Decodable { let connections: [DBConnection] }
        return try JSONDecoder().decode(Profiles.self, from: Data(contentsOf: file)).connections.filter {
            $0.kind != .sample && $0.allowsAgentQueries
        }
    }

    private static func query(_ sql: String?, on id: String, directory: URL) async throws -> QueryResult {
        if id == "demo" {
            let database = try SQLiteDatabase(path: ":memory:")
            try await database.seed()
            return try await database.executeAgentQuery(sql ?? "SELECT name, type FROM sqlite_schema WHERE type IN ('table', 'view') ORDER BY name")
        }
        let connection = try connection(id, in: directory)
        if let sql, connection.kind == .oracle, SQLStatementLocator.selectStatement(in: sql) == nil {
            throw DatabaseError("Enter one Oracle SELECT statement.")
        }
        if let sql, connection.kind == .mongodb, MongoQueryDocument.singleStatement(in: sql) == nil {
            throw DatabaseError("Enter one MongoDB find query.")
        }
        let password = connection.needsPassword ? try PasswordKeychain.read(for: connection.id) : ""
        let runtime = DatabaseSessions.bundledRuntime
        do {
            if connection.kind == .oracle {
                let database = OracleDatabase(connection: connection, runtime: runtime)
                try await database.connect(password: password)
                return try await database.executeAgentQuery(sql ?? """
                    SELECT owner, object_name, object_type FROM all_objects
                    WHERE object_type IN ('TABLE', 'VIEW')
                    ORDER BY CASE WHEN owner = USER THEN 0 ELSE 1 END, owner, object_name
                    """)
            }
            let database = MongoDatabase(connection: connection, runtime: runtime)
            try await database.connect(password: password)
            if let sql { return try await database.executeAgentQuery(sql) }
            return try await database.agentCollections()
        } catch let error as OracleConnectionFailure where error.stage == .session {
            throw DatabaseError(String(DiagnosticRedactor.redact(error.message, password: password).prefix(512)))
        } catch {
            throw DatabaseError("Could not query the saved connection. Check its connection details in dbdbdeep.")
        }
    }

    private static func connection(_ id: String, in directory: URL) throws -> DBConnection {
        guard let identifier = UUID(uuidString: id),
              let connection = try enabledConnections(in: directory).first(where: { $0.id == identifier }) else {
            throw DatabaseError("Choose an enabled remote connection ID from 'agent connections'.")
        }
        return connection
    }

    static func executeWrite(
        _ sql: String, on id: String, directory: URL, confirm: (String, DBConnection) -> Bool
    ) async throws -> QueryResult {
        let target = try connection(id, in: directory)
        let statement = target.kind == .oracle ? SQLStatementLocator.writeStatement(in: sql) : MongoQueryDocument.writeStatement(in: sql)
        guard let statement else {
            throw DatabaseError("Use one Oracle INSERT, UPDATE or DELETE, or one MongoDB insert, update or delete JSON command.")
        }
        guard confirm(statement.text, target) else {
            throw DatabaseError("Write cancelled before execution.")
        }
        guard try connection(id, in: directory) == target else {
            throw DatabaseError("The connection changed during approval. Review the updated connection and try again.")
        }

        let password = target.needsPassword ? try PasswordKeychain.read(for: target.id) : ""
        let runtime = DatabaseSessions.bundledRuntime
        do {
            if target.kind == .oracle {
                let database = OracleDatabase(connection: target, runtime: runtime)
                try await database.connect(password: password)
                let result = try await database.execute(statement.text)
                _ = try await database.commit()
                return result
            }
            let database = MongoDatabase(connection: target, runtime: runtime)
            try await database.connect(password: password)
            return try await database.execute(statement.text)
        } catch {
            let message = DiagnosticRedactor.redact(error.localizedDescription, password: password)
            throw DatabaseError("Write success could not be confirmed. Verify the database state before retrying. " + String(message.prefix(512)))
        }
    }

    private static func readQuery() throws -> String {
        let input = FileHandle.standardInput
        guard isatty(input.fileDescriptor) == 0 else { throw DatabaseError("Pass the query on stdin.") }
        var data = Data()
        while let chunk = try input.read(upToCount: maximumQueryBytes + 1 - data.count), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= maximumQueryBytes else { throw DatabaseError("Query exceeds 64 KiB.") }
        }
        guard let sql = String(data: data, encoding: .utf8),
              !sql.contains("\0"),
              !sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DatabaseError("Pass one nonempty UTF-8 query on stdin.")
        }
        return sql
    }

    private static func writeResult(_ result: QueryResult, encoder: JSONEncoder) throws {
        var preview = result
        if let documents = result.documents {
            preview.columns = []
            preview.rows = []
            preview.documents = try boundedPrefix(documents, encoder: encoder)
            preview.truncated = result.truncated || preview.documents?.count != documents.count
        } else {
            preview.rows = try boundedPrefix(result.rows, encoder: encoder)
            preview.truncated = result.truncated || preview.rows.count != result.rows.count
        }
        try write(Response(result: preview), encoder: encoder)
    }

    private static func boundedPrefix<Value: Encodable>(_ values: [Value], encoder: JSONEncoder) throws -> [Value] {
        var remaining = maximumResponseBytes - 16 * 1024
        var count = 0
        for value in values.prefix(100) {
            remaining -= try encoder.encode(value).count + 1
            guard remaining >= 0 else { break }
            count += 1
        }
        return Array(values.prefix(count))
    }

    private static func write<Value: Encodable>(_ value: Value, encoder: JSONEncoder) throws {
        var data = try encoder.encode(value)
        guard data.count < maximumResponseBytes else {
            throw DatabaseError("Response exceeds 256 KiB. Select fewer columns or use a smaller projection.")
        }
        data.append(0x0A)
        try FileHandle.standardOutput.write(contentsOf: data)
    }
}
