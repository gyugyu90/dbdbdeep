import Foundation

public typealias ConnectionEventHandler = @Sendable (ConnectionEvent) async -> Void

private final class ProcessErrorBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk.prefix(max(0, 8192 - data.count)))
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private final class OracleRequestWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()

    init(_ handle: FileHandle) {
        self.handle = handle
        _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    func send(_ fields: [String]) throws {
        lock.lock()
        defer { lock.unlock() }
        for field in fields {
            let bytes = Data(field.utf8)
            var size = UInt32(bytes.count).bigEndian
            try withUnsafeBytes(of: &size) { try handle.write(contentsOf: Data($0)) }
            try handle.write(contentsOf: bytes)
        }
    }

    func cancel(_ id: String) {
        DispatchQueue.global(qos: .userInitiated).async { try? self.send(["cancel", id]) }
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        try? handle.close()
    }
}

private final class OracleQueryInterruption: @unchecked Sendable {
    private let lock = NSLock()
    private let writer: OracleRequestWriter
    private let id: String
    private var sent = false
    private var cancelled = false

    init(writer: OracleRequestWriter, id: String) {
        self.writer = writer
        self.id = id
    }

    func didSend() {
        lock.lock()
        defer { lock.unlock() }
        sent = true
        if cancelled { writer.cancel(id) }
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        if sent { writer.cancel(id) }
    }
}

private final class OracleSession {
    let process = Process()
    let input = Pipe()
    let output = Pipe()
    private let errors = Pipe()
    private let errorBuffer = ProcessErrorBuffer()
    let writer: OracleRequestWriter

    private init(connection: DBConnection, runtime: URL) throws {
        let java = runtime.appendingPathComponent("jre/bin/java")
        let classes = runtime.appendingPathComponent("classes")
        guard FileManager.default.isExecutableFile(atPath: java.path),
              FileManager.default.fileExists(atPath: classes.appendingPathComponent("OracleBridge.class").path) else {
            throw OracleConnectionFailure(message: "Oracle 런타임 파일이 없습니다. scripts/build-app.sh로 앱을 다시 빌드해 주세요.", details: ["Runtime: \(runtime.path)"], stage: .runtime)
        }
        let libraries = OracleDriverLibraries.resolve(connection: connection, runtime: runtime)
        try OracleDriverLibraries.validate(libraries)
        writer = OracleRequestWriter(input.fileHandleForWriting)
        process.executableURL = java
        process.arguments = ["-Djava.awt.headless=true", "-cp", ([classes.path] + libraries.map(\.path)).joined(separator: ":"), "OracleBridge"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        let buffer = errorBuffer
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            else { buffer.append(data) }
        }
        try process.run()
    }

    static func open(connection: DBConnection, password: String, runtime: URL, onEvent: ConnectionEventHandler) async throws -> OracleSession {
        await onEvent(ConnectionEvent(stage: .runtime, message: "번들 Oracle 런타임 확인 · \(runtime.path)"))
        do {
            let session = try OracleSession(connection: connection, runtime: runtime)
            await onEvent(ConnectionEvent(stage: .runtime, level: .success, message: "Java 브리지 프로세스를 시작했습니다."))
            let libraries = OracleDriverLibraries.resolve(connection: connection, runtime: runtime)
            await onEvent(ConnectionEvent(stage: .driver, message: "사용하는 JAR 파일:\n" + libraries.map(\.path).joined(separator: "\n")))
            try session.send([connection.jdbcURL, connection.username, password])
            while true {
                switch try session.receiveFrame() {
                case .event(let event):
                    await onEvent(ConnectionEvent(stage: event.stage, level: event.level, message: DiagnosticRedactor.redact(event.message, password: password), date: event.date))
                case .failure(let failure): throw failure
                case .result: return session
                }
            }
        } catch let failure as OracleConnectionFailure { throw failure.redacted(password: password) }
        catch {
            throw OracleConnectionFailure(message: DiagnosticRedactor.redact(error.localizedDescription, password: password), stage: .runtime)
        }
    }

    deinit {
        errors.fileHandleForReading.readabilityHandler = nil
        writer.close()
        if process.isRunning { process.terminate() }
    }

    private func send(_ fields: [String]) throws {
        guard process.isRunning else { throw DatabaseError("Oracle 세션이 종료되었습니다. 다시 연결해 주세요.") }
        try writer.send(fields)
    }

    private func readExactly(_ count: Int) throws -> Data {
        var data = Data()
        while data.count < count {
            guard let part = try output.fileHandleForReading.read(upToCount: count - data.count), !part.isEmpty else {
                let details = errorBuffer.text
                throw OracleConnectionFailure(message: "Oracle 브리지의 응답이 종료되었습니다. \(details.isEmpty ? "연결 또는 런타임 상태를 확인해 주세요." : details)", stage: .runtime)
            }
            data.append(part)
        }
        return data
    }

    private func receivePayload() throws -> Data {
        let header = try readExactly(4)
        let size = header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard size <= 64_000_000 else { throw DatabaseError("Oracle 응답이 너무 큽니다.") }
        return try readExactly(Int(size))
    }

    private func receiveFrame() throws -> OracleBridgeFrame { try OracleBridgeFrame.decode(receivePayload()) }

    func exportCSV(_ sql: String, to destination: URL, onProgress: QueryExportProgressHandler) throws -> QueryExportSummary {
        try send(["exportCSV", sql, destination.path])
        while true {
            switch try QueryExportFrame.decode(receivePayload()) {
            case .progress(let rows): onProgress(rows)
            case .complete(let summary): return summary
            case .failure(let failure): throw failure
            }
        }
    }

    func request(_ action: String, sql: String = "", afterSending: () -> Void = {}) throws -> QueryResult {
        try send([action, sql])
        afterSending()
        switch try receiveFrame() {
        case .result(let result): return result
        case .failure(let failure): throw failure
        case .event: throw DatabaseError("예상하지 못한 Oracle 응답입니다. 앱을 다시 실행해 주세요.")
        }
    }
}

public actor OracleDatabase {
    private let connection: DBConnection
    private let runtime: URL
    private var session: OracleSession?

    public init(connection: DBConnection, runtime: URL) {
        self.connection = connection; self.runtime = runtime
    }

    public func connect(password: String, onEvent: @escaping ConnectionEventHandler = { _ in }) async throws {
        session = try await OracleSession.open(connection: connection, password: password, runtime: runtime, onEvent: onEvent)
    }

    public func execute(_ sql: String) throws -> QueryResult {
        guard let session else { throw DatabaseError("먼저 Oracle에 연결해 주세요.") }
        guard !sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw DatabaseError("실행할 SQL을 입력해 주세요.") }
        return try session.request("execute", sql: sql)
    }

    public func executeCancellable(_ sql: String) async throws -> QueryResult {
        try Task.checkCancellation()
        guard let session else { throw DatabaseError("먼저 Oracle에 연결해 주세요.") }
        guard !sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw DatabaseError("실행할 SQL을 입력해 주세요.") }
        let id = UUID().uuidString
        let writer = session.writer
        let interruption = OracleQueryInterruption(writer: writer, id: id)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            do {
                return try session.request("execute:\(id)", sql: sql, afterSending: interruption.didSend)
            } catch let failure as OracleConnectionFailure where failure.errorCode == 1013 && Task.isCancelled {
                throw CancellationError()
            }
        } onCancel: {
            interruption.cancel()
        }
    }

    public func exportCSV(_ sql: String, to destination: URL, onProgress: QueryExportProgressHandler = { _ in }) throws -> QueryExportSummary {
        guard let session, let query = SQLStatementLocator.selectStatement(in: sql) else {
            throw DatabaseError("Full export requires an Oracle connection and one SELECT query.")
        }
        let output = try AtomicQueryExport(destination: destination)
        defer { output.discard() }
        let summary = try session.exportCSV(query.text, to: output.temporary, onProgress: onProgress)
        try output.finish()
        return summary
    }

    public func validateConnection() throws {
        guard let session else { throw DatabaseError("연결된 세션이 없습니다.") }
        _ = try session.request("validate")
    }

    public func executeAgentQuery(_ sql: String) throws -> QueryResult {
        guard let session, let statement = SQLStatementLocator.selectStatement(in: sql) else {
            throw DatabaseError("An Oracle connection and one SELECT statement are required.")
        }
        return try session.request("agentSelect", sql: statement.text)
    }

    public func commit() throws -> QueryResult {
        guard let session else { throw DatabaseError("연결된 세션이 없습니다.") }
        return try session.request("commit")
    }

    public func rollback() throws -> QueryResult {
        guard let session else { throw DatabaseError("연결된 세션이 없습니다.") }
        return try session.request("rollback")
    }

    public func disconnect() { session = nil }

    private func schemaQuery(_ sql: String) throws -> QueryResult {
        guard let session else { throw DatabaseError("먼저 Oracle에 연결해 주세요.") }
        let result = try session.request("schema", sql: sql)
        guard !result.truncated else { throw DatabaseError("스키마가 100,000개 항목을 초과했습니다. 메타데이터 조회 범위를 줄여 주세요.") }
        return result
    }

    public func schema() throws -> [SchemaTable] {
        let tables = try schemaQuery("SELECT table_name, 'TABLE' AS object_type FROM user_tables UNION ALL SELECT view_name, 'VIEW' FROM user_views ORDER BY 1")
        let columns = try schemaQuery("""
        SELECT c.table_name, c.column_name, c.data_type,
               CASE WHEN p.column_name IS NOT NULL THEN 'Y' ELSE 'N' END AS is_pk, c.nullable, m.comments
        FROM user_tab_columns c
        LEFT JOIN user_col_comments m ON c.table_name = m.table_name AND c.column_name = m.column_name
        LEFT JOIN (
            SELECT cc.table_name, cc.column_name
            FROM user_cons_columns cc JOIN user_constraints k ON cc.constraint_name = k.constraint_name
            WHERE k.constraint_type = 'P'
        ) p ON c.table_name = p.table_name AND c.column_name = p.column_name
        ORDER BY c.table_name, c.column_id
        """)
        return Self.makeSchema(tables: tables, columns: columns)
    }

    static func makeSchema(tables: QueryResult, columns: QueryResult) -> [SchemaTable] {
        return tables.rows.compactMap { row in
            guard row.count >= 2, let name = row[0] else { return nil }
            return SchemaTable(name: name, isView: row[1] == "VIEW", columns: columns.rows.filter { $0.count >= 6 && $0[0] == name }.compactMap { column in
                guard let columnName = column[1] else { return nil }
                return SchemaColumn(name: columnName, type: column[2] ?? "", primaryKey: column[3] == "Y", nullable: column[4] == "Y", comment: column[5])
            })
        }
    }
}
