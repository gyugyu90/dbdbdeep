import AppKit
import DBDeepCore

@MainActor
enum AgentWriteApproval {
    static func confirm(_ statement: String, on connection: DBConnection) -> Bool {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Run this database write?"
        let outcome = connection.kind == .oracle ? "The change will be committed after execution." : "MongoDB applies the change immediately."
        let account = connection.username.isEmpty ? [] : ["User: \(connection.username)"]
        alert.informativeText = (["\(connection.name) · \(connection.databaseName)", connection.subtitle] + account + [outcome]).joined(separator: "\n")
        let command = NSScrollView(frame: NSRect(x: 0, y: 0, width: 480, height: 184))
        command.borderType = .bezelBorder
        command.hasVerticalScroller = true
        let text = NSTextView(frame: command.bounds)
        text.string = statement
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.textContainerInset = NSSize(width: 8, height: 8)
        text.isEditable = false
        text.isVerticallyResizable = true
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.autoresizingMask = [.width]
        text.textContainer?.containerSize = NSSize(width: command.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        text.textContainer?.widthTracksTextView = true
        command.documentView = text
        command.setAccessibilityLabel("Database command to approve")
        alert.accessoryView = command
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\r"
        let approve = alert.addButton(withTitle: "Run write")
        approve.keyEquivalent = ""
        approve.hasDestructiveAction = true
        app.activate()
        return alert.runModal() == .alertSecondButtonReturn
    }
}
