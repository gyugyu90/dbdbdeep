public enum QueryInterruption: Error, Sendable {
    case sqliteTransactionRolledBack
    case mongoSessionClosed
}
