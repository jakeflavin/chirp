import Foundation

/// Long text goes to agents a page at a time, so one call never floods the agent's context. A page ends
/// at a paragraph, line or sentence break where it can, never in the middle of a word.
public enum AgentPaging {
    /// About 6,000 words of English.
    public static let pageCharacters = 36_000
    /// The most lines of a transcript in one page.
    public static let pageLines = 400

    public struct Page: Equatable, Sendable {
        public var text: String
        /// Where the next page starts, as a cursor to hand back; nil on the last page.
        public var next: String?
        /// Characters in the whole text.
        public var total: Int
    }

    /// The page of `text` that starts at `cursor` (a character offset written as text; nil or bad: the start).
    public static func page(of text: String, cursor: String?, size: Int = pageCharacters) -> Page {
        let characters = Array(text)
        let start = min(max(Int(cursor ?? "") ?? 0, 0), characters.count)
        guard characters.count - start > size else {
            return Page(text: String(characters[start...]), next: nil, total: characters.count)
        }
        let limit = start + size
        // Back from the limit to the nicest break in the last fifth of the page.
        let floor = start + size * 4 / 5
        var end = limit
        for breaker in ["\n\n", "\n", ". ", " "] {
            if let found = lastBreak(in: characters, from: floor, to: limit, matching: Array(breaker)) {
                end = found
                break
            }
        }
        return Page(text: String(characters[start..<end]), next: String(end), total: characters.count)
    }

    /// The offset just after the last `pattern` that ends between `from` and `to`.
    private static func lastBreak(in characters: [Character], from: Int, to: Int, matching pattern: [Character]) -> Int? {
        var index = to - pattern.count
        while index >= from {
            if Array(characters[index..<(index + pattern.count)]) == pattern { return index + pattern.count }
            index -= 1
        }
        return nil
    }

    /// A slice of a list from `cursor` (an index written as text), and the cursor for the rest.
    public static func slice<T>(_ items: [T], cursor: String?, limit: Int) -> (items: [T], next: String?) {
        let start = min(max(Int(cursor ?? "") ?? 0, 0), items.count)
        let end = min(start + max(limit, 1), items.count)
        return (Array(items[start..<end]), end < items.count ? String(end) : nil)
    }
}

/// A long piece of work an agent started: a transcription or a summary. Kept in memory while Chirp runs.
public struct AgentJob: Sendable, Equatable {
    public enum State: String, Sendable {
        case waiting, running, done, failed, cancelled
    }

    public var id: String
    public var tool: String
    public var agent: String
    public var state: State
    /// How far along: seconds of sound transcribed, or parts summarized.
    public var done: Double
    public var total: Double?
    public var message: String?
    public var result: ToolResult?
    public var started: Date

    public init(id: String, tool: String, agent: String, started: Date) {
        self.id = id
        self.tool = tool
        self.agent = agent
        self.state = .waiting
        self.done = 0
        self.started = started
    }

    /// A call still going after this long hands the agent a job instead of its answer.
    public static let answerWithin: TimeInterval = 20
    /// Finished jobs are forgotten after this long.
    public static let keep: TimeInterval = 2 * 3600

    public var isFinished: Bool { state == .done || state == .failed || state == .cancelled }

    /// What get_job returns while it runs, or when it has finished without a result.
    public var status: JSON {
        var object: [String: JSON] = ["job": .string(id), "tool": .string(tool), "state": .string(state.rawValue), "progress": .double(done)]
        if let total { object["total"] = .double(total) }
        if let message { object["message"] = .string(message) }
        return .object(object)
    }

    /// Makes a short id agents can pass back.
    public static func newID() -> String {
        "job-" + UUID().uuidString.prefix(8).lowercased()
    }
}
