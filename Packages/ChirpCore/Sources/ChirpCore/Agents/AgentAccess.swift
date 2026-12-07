import Foundation

/// What an agent may see in the library, as the person chooses in Settings › Agents. Each is a switch.
public enum AgentKind: String, CaseIterable, Identifiable, Sendable, Codable {
    case meetings, notes, documents, dictations

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .meetings: "Meetings"
        case .notes: "Notes"
        case .documents: "Documents"
        case .dictations: "Dictations"
        }
    }

    /// The library kinds it covers. A legacy draft (`note`) is listed with documents, as in the Library.
    public var itemKinds: [ItemKind] {
        switch self {
        case .meetings: [.meeting]
        case .notes: [.voiceNote]
        case .documents: [.document, .note]
        case .dictations: [.dictation]
        }
    }

    public static func of(_ kind: ItemKind) -> AgentKind {
        switch kind {
        case .meeting: .meetings
        case .voiceNote: .notes
        case .document, .note: .documents
        case .dictation: .dictations
        }
    }

    /// One of them, as tools name an item's kind.
    public var itemName: String {
        switch self {
        case .meetings: "meeting"
        case .notes: "note"
        case .documents: "document"
        case .dictations: "dictation"
        }
    }

    /// Where its switch is saved.
    public var settingsKey: String { "agents.share." + rawValue }

    /// Dictations are off until switched on: they are words typed into other apps, often private.
    public var sharedByDefault: Bool { self != .dictations }
}

/// What agents are allowed to see, read from the saved switches.
public struct AgentAccess: Equatable, Sendable {
    public var shared: Set<AgentKind>

    public init(shared: Set<AgentKind>) { self.shared = shared }

    /// A switch never saved is at its default.
    public init(read: (String) -> Bool?) {
        shared = Set(AgentKind.allCases.filter { read($0.settingsKey) ?? $0.sharedByDefault })
    }

    public func allows(_ kind: ItemKind) -> Bool { shared.contains(AgentKind.of(kind)) }

    /// The library kinds visible, narrowed to those asked for (none asked for: all visible ones).
    public func itemKinds(asked: [AgentKind]?) -> [ItemKind] {
        let wanted = asked.map(Set.init) ?? shared
        return AgentKind.allCases.filter { wanted.contains($0) && shared.contains($0) }.flatMap(\.itemKinds)
    }
}

/// An agent the person allowed. Known by the name it gives and the app it runs in (the program that
/// started `chirp-mcp`), so a different program using the same name is asked again.
public struct AgentApproval: Codable, Equatable, Sendable, Identifiable {
    public var name: String
    /// The app or program that started the relay, as a path; empty when it could not be told.
    public var program: String
    public var allowedAt: Date

    public var id: String { name + "\u{1F}" + program }

    public init(name: String, program: String, allowedAt: Date) {
        self.name = name
        self.program = program
        self.allowedAt = allowedAt
    }

    /// The program's short name for the question and Settings: the app bundle's name, or the file's.
    public static func shortName(of program: String) -> String {
        guard !program.isEmpty else { return "an unknown program" }
        let parts = program.split(separator: "/")
        if let app = parts.last(where: { $0.hasSuffix(".app") }) { return String(app.dropLast(4)) }
        return String(parts.last ?? Substring(program))
    }
}

/// One line of the activity list in Settings › Agents. Never holds what was searched for, said, written or
/// returned: only which agent, which tool, and counts (AGENTS.md: never log content).
public struct AgentActivity: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var date: Date
    public var agent: String
    public var tool: String
    /// "8 results", "meeting, 4,210 words", "not allowed", "failed".
    public var outcome: String
    /// For a write: what Undo needs (the item id it made or changed). Nil when there is nothing to undo.
    public var undo: AgentUndo?

    public init(id: UUID = UUID(), date: Date, agent: String, tool: String, outcome: String, undo: AgentUndo? = nil) {
        self.id = id
        self.date = date
        self.agent = agent
        self.tool = tool
        self.outcome = outcome
        self.undo = undo
    }

    public static let keepDays = 30

    /// Drops lines older than the keep period, and keeps at most `limit` of the newest.
    public static func pruned(_ entries: [AgentActivity], now: Date, limit: Int = 1000) -> [AgentActivity] {
        let cutoff = now.addingTimeInterval(-Double(keepDays) * 86_400)
        return Array(entries.filter { $0.date >= cutoff }.sorted { $0.date > $1.date }.prefix(limit))
    }
}

/// How to take back something an agent wrote.
public enum AgentUndo: Codable, Equatable, Sendable {
    /// Delete the note it made.
    case deleteItem(Int64)
    /// Put a note's Markdown back as it was.
    case restoreNote(Int64, markdown: String)
    /// Put an item back in its folder (nil: none) and its pin back.
    case restorePlace(Int64, folder: Int64?, starred: Bool)
    /// Remove a word it added to the dictionary.
    case removeWord(Int64)
}
